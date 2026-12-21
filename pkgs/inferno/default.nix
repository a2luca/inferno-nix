{pkgs ? import <nixpkgs> {}}:
pkgs.rustPlatform.buildRustPackage {
  pname = "inferno-aoip";
  version = "0.5.0";

  src = pkgs.fetchgit {
    url = "https://gitlab.com/lumifaza/inferno";
    rev = "9767558e0905c9e9c960f5a60e050fbdc38300b7";
    fetchSubmodules = true;
    hash = "sha256-tbJu/B0lEUTOEBpOGFoA6UaT9TOeMD44gI6x9elHNq0=";
  };

  cargoLock.lockFile = ./Cargo.lock;

  cargoBuildFlags = ["--workspace"];

  nativeBuildInputs = [pkgs.pkg-config];
  buildInputs = [pkgs.alsa-lib];

  doCheck = false;

  # Upstream runs its flow threads at SCHED_FIFO 81 (TX) and 80 (RX), above
  # threaded IRQ handlers (50, e.g. with threadirqs/musnix). A busy flow thread
  # then starves disk and network interrupts and the machine hangs until a
  # watchdog fires. Keep them below the IRQ threads. Inferno ignores a failed
  # priority request, so a lower RLIMIT_RTPRIO is safe too.
  postPatch = ''
    substituteInPlace inferno_aoip/src/device_server/flows_tx.rs \
      --replace-fail "set_current_thread_realtime(81)" "set_current_thread_realtime(44)"
    substituteInPlace inferno_aoip/src/device_server/flows_rx.rs \
      --replace-fail "set_current_thread_realtime(80)" "set_current_thread_realtime(43)"
  '';

  installPhase = ''
    runHook preInstall
    releaseDir=$(find target -mindepth 2 -maxdepth 3 -name release -type d | head -1)
    install -Dm755 "$releaseDir/inferno2pipe" $out/bin/inferno2pipe
    so=$(find "$releaseDir" -maxdepth 1 -name 'libasound_module_pcm_inferno.so' | head -1)
    install -Dm755 "$so" $out/lib/alsa-lib/libasound_module_pcm_inferno.so
    runHook postInstall
  '';

  meta = with pkgs.lib; {
    description = "Unofficial Dante AoIP implementation — ALSA virtual soundcard and capture tool";
    license = with licenses; [gpl3Plus];
    mainProgram = "inferno2pipe";
  };
}
