{
  pkgs,
  lib,
  config,
  ...
}: let
  cfg = config.services.inferno;

  # Named ALSA PCM carrying the device settings. PipeWire truncates
  # api.alsa.path to 63 characters, which cuts off an inline
  # "inferno:NAME=...,BIND_IP=..." string, so nodes refer to this name.
  pcmName = "inferno_device";

  # statime writes its PTP state (JSON) to whoever connects to this socket.
  observationPath = "/run/statime-inferno/observation";

  # Neutral channel labels: with surround labels (FL FR RL RR) PipeWire
  # upmixes stereo streams onto channels 3/4 as well.
  positions = channels: map (i: "AUX${toString i}") (lib.range 0 (channels - 1));

  # One stereo sink per channel pair ("Dante 1/2", "Dante 3/4", ...) that
  # feeds the matching two channels of inferno-out. They are plain loopbacks
  # in the PipeWire config and never touch the Inferno device itself.
  stereoOutput = pair: let
    first = pair * 2;
    label = "${toString (first + 1)}/${toString (first + 2)}";
    id = "${toString (first + 1)}-${toString (first + 2)}";
  in {
    name = "libpipewire-module-loopback";
    args = {
      "node.description" = "Dante ${label}";
      "audio.position" = ["FL" "FR"];
      "capture.props" =
        {
          "node.name" = "inferno-out-${id}";
          "media.class" = "Audio/Sink";
        }
        # the first pair becomes the default output
        // lib.optionalAttrs (pair == 0) {"priority.session" = 3000;};
      "playback.props" = {
        "node.name" = "inferno-out-${id}.playback";
        "audio.position" = ["AUX${toString first}" "AUX${toString (first + 1)}"];
        "target.object" = "inferno-out";
        "stream.dont-remix" = true;
        "node.passive" = true;
      };
    };
  };

  node = {
    factory,
    name,
    description,
    mediaClass,
    channels,
  }: ''
    {
      object.linger=1
      factory.name=${factory}
      node.name=${name}
      node.description="${description}"
      media.class=${mediaClass}
      api.alsa.path=${pcmName}
      audio.channels=${toString channels}
      audio.position=[${lib.concatStringsSep " " (positions channels)}]
      session.suspend-timeout-seconds=0
      node.pause-on-idle=false
      node.suspend-on-idle=false
      node.always-process=true
      api.alsa.headroom=128
      api.alsa.pcm.card=999
      priority.driver=${toString cfg.driverPriority}
    }'';

  inferno-start = pkgs.writeShellApplication {
    name = "inferno-start";
    runtimeInputs = [config.services.pipewire.package pkgs.coreutils pkgs.gnugrep pkgs.iproute2 pkgs.socat pkgs.jq];
    text = ''
      if pw-cli ls Node | grep -q 'node.name = "inferno-out"'; then
        echo "Inferno nodes already exist."
        exit 0
      fi
      # Inferno panics, taking the whole PipeWire process down, when the
      # interface has no IPv4 address yet (e.g. right after boot).
      until ip -4 -o addr show dev ${lib.escapeShellArg cfg.interface} | grep -q inet; do
        sleep 1
      done
      # Inferno's transmitter dies for good (Dante Out stalls, every stream
      # into it times out) when a Dante flow is requested before the PTP
      # clock is valid. Create the nodes only once statime has held a
      # settled port state (Slave, or Master when nobody else is) for a few
      # seconds, so the device is not announced before its clock is ready.
      stable=0
      for _ in $(seq ${toString cfg.ptpLockTimeout}); do
        state=$(socat -u UNIX-CONNECT:${observationPath} - 2>/dev/null \
          | jq -r '.instance.port_ds[0].port_state' 2>/dev/null || true)
        case "$state" in
          Slave | Master) stable=$((stable + 1)) ;;
          *) stable=0 ;;
        esac
        [ "$stable" -ge 3 ] && break
        sleep 1
      done
      if [ "$stable" -ge 3 ]; then
        echo "PTP port is $state."
      else
        echo "PTP not settled after ${toString cfg.ptpLockTimeout}s (state: ''${state:-unknown}); creating nodes anyway." >&2
      fi
      # pw-cli blocks until the node is active; the lingering node stays and
      # PipeWire keeps retrying until statime has a PTP lock.
      timeout 2 pw-cli create-node adapter '${node {
        factory = "api.alsa.pcm.sink";
        name = "inferno-out";
        description = "Dante Out";
        mediaClass = "Audio/Sink";
        channels = cfg.txChannels;
      }}' || true
      timeout 2 pw-cli create-node adapter '${node {
        factory = "api.alsa.pcm.source";
        name = "inferno-in";
        description = "Dante In";
        mediaClass = "Audio/Source";
        channels = cfg.rxChannels;
      }}' || true
      echo "Inferno nodes created. PipeWire activates them once the PTP clock is ready."
    '';
  };

  inferno-stop = pkgs.writeShellApplication {
    name = "inferno-stop";
    runtimeInputs = [config.services.pipewire.package pkgs.gawk pkgs.findutils];
    text = ''
      pw-cli list-objects \
        | awk '/id [0-9]+, type PipeWire:Interface:Node/{id=$2; sub(/,$/,"",id)} /node\.name = "inferno-(out|in)"/{print id}' \
        | xargs -r -I{} pw-cli destroy {}
    '';
  };
in {
  options.services.inferno = with lib; {
    enable = mkEnableOption "Inferno AoIP Dante-compatible virtual soundcard";

    interface = mkOption {
      type = types.nonEmptyStr;
      example = "enp0s31f6";
      description = "Network interface on the Dante network (PTP and audio).";
    };

    name = mkOption {
      type = types.str;
      default = config.networking.hostName;
      defaultText = literalExpression "config.networking.hostName";
      description = "Device name shown in Dante Controller.";
    };

    rxChannels = mkOption {
      type = types.ints.positive;
      default = 8;
      description = "Number of Dante receive channels (Dante In).";
    };

    txChannels = mkOption {
      type = types.ints.positive;
      default = 8;
      description = "Number of Dante transmit channels (Dante Out).";
    };

    sampleRate = mkOption {
      type = types.enum [44100 48000 88200 96000];
      default = 48000;
      description = "Sample rate PipeWire is pinned to.";
    };

    quantum = mkOption {
      type = types.ints.positive;
      default = 256;
      description = ''
        PipeWire buffer size in frames, pinned (min = max). Inferno cannot
        survive a restart of its ALSA device, which PipeWire performs whenever
        a stream changes the graph's quantum or rate; that leaves PipeWire
        spinning at 100 % CPU and can lock up the machine.
      '';
    };

    maxRealtimePriority = mkOption {
      type = types.ints.between 1 99;
      default = 45;
      description = ''
        RLIMIT_RTPRIO of the PipeWire user service hosting Inferno. Below 50,
        the priority of threaded IRQ handlers, so audio cannot starve them.
      '';
    };

    driverPriority = mkOption {
      type = types.ints.unsigned;
      default = 30000;
      description = ''
        priority.driver of the Dante nodes. Higher than any ALSA card
        (WirePlumber gives those up to ~2000), so when a local card is linked
        to Inferno the PTP-locked Dante clock drives the graph and the card
        follows with adaptive resampling, not the other way round.
      '';
    };

    stereoOutputs = mkEnableOption ''
      stereo outputs "Dante 1/2", "Dante 3/4", ... (one per pair of transmit
      channels) so apps can be sent to a specific pair. "Dante 1/2" becomes
      the default output'';

    autostart = {
      enable = mkEnableOption ''
        creating the Dante Out/In nodes when the given user's PipeWire starts.
        Without it, run inferno-start / inferno-stop manually'';

      user = mkOption {
        type = types.str;
        description = "User whose PipeWire session hosts Inferno (only one Inferno per host).";
      };
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the Dante, PTP and mDNS ports, and the ephemeral UDP range
        Inferno receives audio on (its RX sockets bind to port 0).
      '';
    };

    package = mkPackageOption pkgs "inferno" {};

    statimedPackage = mkPackageOption pkgs "statime-inferno" {};

    ptpLockTimeout = mkOption {
      type = types.ints.positive;
      default = 120;
      description = ''
        Seconds inferno-start waits for statime to settle into a PTP port
        state (Slave or Master) before creating the nodes regardless.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      environment = {
        systemPackages = [cfg.package];
        etc = {
          "statime-inferno/inferno-ptpv1.toml".text = ''
            loglevel = "warn"
            sdo-id = 0
            domain = 0
            priority1 = 251
            virtual-system-clock = true
            virtual-system-clock-base = "tai"
            usrvclock-export = true

            [observability]
            observation-path = "${observationPath}"

            [[port]]
            interface = "${cfg.interface}"
            network-mode = "ipv4"
            hardware-clock = "auto"
            protocol-version = "PTPv1"
          '';
          "asound.conf".text = ''
            pcm_type.inferno {
              lib ${cfg.package}/lib/alsa-lib/libasound_module_pcm_inferno.so
            }

            pcm.inferno {
              type inferno
              @args.NAME { type string }
              @args.DEVICE_ID { type string }
              @args.BIND_IP { type string }
              @args.SAMPLE_RATE { type string }
              @args.PROCESS_ID { type string }
              @args.ALT_PORT { type string }
              @args.RX_CHANNELS { type string }
              @args.TX_CHANNELS { type string }
              @args.CLOCK_PATH { type string }
              @args.RX_LATENCY_NS { type string }
              @args.TX_LATENCY_NS { type string }
              NAME $NAME
              DEVICE_ID $DEVICE_ID
              BIND_IP $BIND_IP
              SAMPLE_RATE $SAMPLE_RATE
              PROCESS_ID $PROCESS_ID
              ALT_PORT $ALT_PORT
              RX_CHANNELS $RX_CHANNELS
              TX_CHANNELS $TX_CHANNELS
              CLOCK_PATH $CLOCK_PATH
              RX_LATENCY_NS $RX_LATENCY_NS
              TX_LATENCY_NS $TX_LATENCY_NS
              hint {
                show on
                description "Inferno AoIP Dante virtual soundcard"
              }
            }

            pcm.${pcmName} {
              type inferno
              NAME "${cfg.name}"
              RX_CHANNELS "${toString cfg.rxChannels}"
              TX_CHANNELS "${toString cfg.txChannels}"
              BIND_IP "${cfg.interface}"
              hint {
                show on
                description "Inferno ${cfg.name} (${cfg.interface})"
              }
            }
          '';
        };
      };

      systemd.services.statime-inferno = {
        description = "Statime PTP daemon for Inferno AoIP";
        after = ["network-online.target"];
        wants = ["network-online.target"];
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "simple";
          # holds the observation socket (0666, readable by inferno-start)
          RuntimeDirectory = "statime-inferno";
          ExecStart = "${cfg.statimedPackage}/bin/statime -c /etc/statime-inferno/inferno-ptpv1.toml";
          Restart = "on-failure";
          RestartSec = 5;
          # CAP_NET_ADMIN: hardware-clock = "auto" enables hardware
          # timestamping on NICs with a PTP clock (e.g. Intel I219); without it
          # statime panics with "Could not open event socket".
          AmbientCapabilities = ["CAP_NET_RAW" "CAP_NET_BIND_SERVICE" "CAP_SYS_TIME" "CAP_NET_ADMIN"];
          # CAP_DAC_OVERRIDE is required so root can write to usrvclock client
          # sockets owned by the PipeWire user (srwxr-xr-x, others have no write).
          # Without it, sendto() to /tmp/usrvclock-client.PID.N returns EACCES
          # and clock overlays never reach PipeWire.
          CapabilityBoundingSet = ["CAP_NET_RAW" "CAP_NET_BIND_SERVICE" "CAP_SYS_TIME" "CAP_DAC_OVERRIDE" "CAP_NET_ADMIN"];
        };
      };

      networking.firewall = lib.mkIf cfg.openFirewall {
        allowedUDPPorts = [
          4455
          8700
          4400
          4440 # ARC: device control (names, channels, subscriptions)
          8800 # Dante/Inferno discovery and control
          319
          320 # PTP event and general messages (IEEE 1588)
          5353 # mDNS
        ];
        allowedUDPPortRanges = [
          {
            # audio RX sockets bind to port 0 (kernel-chosen ephemeral port)
            from = 32768;
            to = 60999;
          }
        ];
      };
    }

    (lib.mkIf config.services.pipewire.enable {
      environment.systemPackages = [inferno-start inferno-stop];

      services.pipewire.extraConfig.pipewire."90-inferno" =
        {
          "context.properties" = {
            "default.clock.rate" = cfg.sampleRate;
            "default.clock.allowed-rates" = [cfg.sampleRate];
            "default.clock.quantum" = cfg.quantum;
            # force-quantum alone is not honoured; min = max is.
            "default.clock.min-quantum" = cfg.quantum;
            "default.clock.max-quantum" = cfg.quantum;
          };
        }
        // lib.optionalAttrs cfg.stereoOutputs {
          "context.modules" = map stereoOutput (lib.range 0 (cfg.txChannels / 2 - 1));
        };

      systemd.user.services = {
        pipewire.serviceConfig = {
          SystemCallFilter = lib.mkForce "@default @aio @io-event @network @process @file-system @basic-io @signal @timer @clock";
          # Keep PipeWire's realtime threads (and Inferno inside it) below
          # threaded IRQ handlers (priority 50) so a busy audio thread cannot
          # starve disk/network interrupts and hang the machine.
          LimitRTPRIO = cfg.maxRealtimePriority;
        };

        inferno = lib.mkIf cfg.autostart.enable {
          description = "Inferno Dante Out/In PipeWire nodes";
          wantedBy = ["pipewire.service" "default.target"];
          after = ["pipewire.service" "wireplumber.service"];
          partOf = ["pipewire.service"];
          unitConfig.ConditionUser = cfg.autostart.user;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # waits for the interface's IPv4 address
            TimeoutStartSec = "10min";
            ExecStart = lib.getExe inferno-start;
          };
        };
      };
    })
  ]);
}
