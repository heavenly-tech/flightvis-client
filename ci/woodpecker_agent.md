# Woodpecker on omarchibald (docker backend, agent v3.20.1)

- Workspace lives in a **per-pipeline volume** at `/woodpecker/src` (`CI_WORKSPACE`). It is **not** a host bind mount.
- The agent only bind-mounts `/var/run/docker.sock`. Do **not** nest `docker run -v "$(pwd):..."` or `-v $CI_WORKSPACE:...` (empty host dir). Use `--volumes-from "$(hostname)" -w "$CI_WORKSPACE"` if a step must spawn Docker. Plain `docker build ci/` from the step container is fine.
- Shared host Docker: unique image tags / container names per pipeline (`CI_COMMIT_SHA`, `CI_PIPELINE_NUMBER`). No `-p` / `--network host`; prefer `--network container:NAME`. Cleanup only removes **this** pipeline's containers/images — never `docker image prune -a`.
- `.woodpecker/*.yml` here use **step images only** (no `volumes: /var/run/docker.sock`). Lint may report “Insufficient trust level to use volumes” until Infra trusts the repo — expected, pending Pablo.

Step images are ephemeral; export `PUB_CACHE="$CI_WORKSPACE/.pub-cache"` and `GRADLE_USER_HOME="$CI_WORKSPACE/.gradle"` at the top of each Flutter step (not in `environment:` — Woodpecker pre-substitutes `${CI_WORKSPACE}` there at config time).