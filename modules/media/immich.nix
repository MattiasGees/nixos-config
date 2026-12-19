# Immich (photo/video backup) — a tenant of the shared PostgreSQL
# (postgresql.nix). With the module defaults (database.enable/createDB) it
# connects over the unix socket with peer auth and adds pgvector + vectorchord
# and the `immich` role/DB to the cluster itself.
#
# Redis (default redis.enable) is a *dedicated* Valkey on its own socket —
# the opposite tradeoff from Postgres: Redis multi-tenancy is weak (shared
# keyspace, apps assume they own the instance) and instances are cheap. Its
# BullMQ queue/cache state is ephemeral and needs no backup.
#
# Machine learning runs on CPU (default); CUDA is a deferred follow-up.
# Prometheus metrics (host, API, repository timings, job queues) on :9283 (API
# worker) and :9284 (microservices worker), opened on tailscale0 only. Not
# Immich's default 8081/8082: Pi-hole's web UI owns 8081.
#
# Since 3.4.3 the metrics servers bind to IMMICH_HOST (`host`) like the app,
# so `host = "::"` (all interfaces, dual-stack) is what lets Prometheus reach
# them over the tailnet. That also puts the web app on all interfaces, but
# :2283 has no firewall hole anywhere, so Caddy stays its only ingress.
#
# mediaLocation is a plain dir inside the existing encrypted `tank/data`
# dataset, so the originals sit on the redundant pool and ride the restic sweep.
#
# NVENC: accelerationDevices exposes the device nodes to the sandboxed unit;
# the driver libs are system-wide (nvidia.nix). If Settings → Video
# Transcoding → NVENC doesn't actually offload (`nvidia-smi` while
# transcoding), the likely cause is unit sandboxing (ProtectSystem /
# PrivateDevices) hiding /dev/nvidia* or /run/opengl-driver/lib — relax that
# and/or add `immich` to the `video` group.
{ ... }:
{
  services.immich = {
    enable = true;
    host = "::"; # see the metrics note above
    mediaLocation = "/srv/data/immich";
    accelerationDevices = [ "/dev/nvidia0" "/dev/nvidiactl" "/dev/nvidia-uvm" ];
    environment = {
      IMMICH_TELEMETRY_INCLUDE = "all";
      IMMICH_API_METRICS_PORT = "9283"; # k8s-config ScrapeConfig polaris-immich
      IMMICH_MICROSERVICES_METRICS_PORT = "9284";
    };
  };
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 9283 9284 ];

  # For a non-default mediaLocation the module only adjusts ownership (tmpfiles
  # `e`), it doesn't create the dir — and tank/data's root is root-owned.
  systemd.tmpfiles.rules = [
    "d /srv/data/immich 0700 immich immich - -"
  ];

  # gunicorn's control server writes $HOME/.gunicorn; the immich-machine-learning
  # service's default HOME is the read-only /var/empty, which logs a (non-fatal)
  # "Operation not permitted" error on every start. Point HOME at the writable
  # cache dir it already uses (XDG_CACHE_HOME=/var/cache/immich).
  systemd.services.immich-machine-learning.environment.HOME = "/var/cache/immich";

  # Keep ML inference on the CPU without rebuilding onnxruntime. nixpkgs builds
  # onnxruntime with OpenVINO on Linux, and immich-ml has no setting to pick a
  # provider: it always prefers OpenVINO, and runs it on device "GPU.<id>" as
  # soon as OpenVINO lists any OpenCL GPU (immich_ml/sessions/ort.py,
  # openvino_device). Here that GPU is the NVIDIA card via its OpenCL ICD, where
  # OpenVINO fails to compile the face/OCR models ([GPU] ProgramBuilder build
  # failed) -> HTTP 500 on every ML request. Pointing the OpenCL ICD loader at
  # an empty vendors dir hides every OpenCL platform from this unit only, so
  # OpenVINO sees no GPU and immich-ml uses device_type "CPU".
  #
  # This replaced a flake overlay building onnxruntime with
  # openvinoSupport = false, which forced a from-source onnxruntime build on
  # polaris whenever a flake update touched it; the stock onnxruntime and
  # immich-machine-learning come from cache.nixos.org.
  systemd.services.immich-machine-learning.environment.OCL_ICD_VENDORS = "/var/empty";
}
