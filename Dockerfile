FROM docker:cli AS docker
FROM python:slim

# whctl uses the current upstream Python. AlgoKit has a narrower Python
# range, so isolate it using the interpreter shipped by stable Debian.
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates coreutils curl git grep mawk python3-venv sed util-linux \
    && rm -rf /var/lib/apt/lists/*

COPY --from=docker /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose

ENV PYTHONDONTWRITEBYTECODE=1 WHCTL_CONTAINER=1
RUN /usr/bin/python3 -m venv /opt/algokit
# A new refresh date invalidates the pip layer even if neither base changed.
ARG ALGOKIT_REFRESH
ARG ALGOKIT_VERSION
RUN /opt/algokit/bin/pip install --no-cache-dir --no-compile "algokit${ALGOKIT_VERSION:+==${ALGOKIT_VERSION}}" \
    && ln -s /opt/algokit/bin/algokit /usr/local/bin/algokit \
    && /opt/algokit/bin/python -c 'from algokit.core import sandbox as s; s.get_docker_compose_yml(name="probe"); s.get_config_json(); s.get_algod_network_template(); s.get_conduit_yaml()' \
    && docker compose version

# AlgoKit opens a log under HOME on import. Keep the root build probe's
# files out of the runtime home used by Compose's arbitrary UID.
ENV HOME=/tmp
COPY --chmod=755 whctl.sh /usr/local/bin/whctl
ENTRYPOINT ["/usr/local/bin/whctl"]
