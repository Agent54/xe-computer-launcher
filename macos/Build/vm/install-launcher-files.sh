#!/bin/sh
set -eu
mkdir -p /opt/xe/runtime /opt/xe/guest-relay /etc/docker
cp /opt/image-runtime/start-services.sh /opt/image-runtime/cleanup-docker-pid.sh /opt/xe/runtime/
cp /opt/image-runtime/daemon.json /etc/docker/daemon.json
cp -R /opt/image-relay/. /opt/xe/guest-relay/
chmod 755 /opt/xe/runtime/*.sh /opt/xe/guest-relay/start-relay.sh /opt/xe/guest-relay/compose-relay
cd /opt/xe/guest-relay
sha256sum -c checksums.txt
test -x ./compose-relay

# Adapt the pinned DinD entrypoint once, in the image. Keep its networking setup;
# replace recursive PID cleanup without a PATH shim. Tini owns both services
# as the image entrypoint, so Docker does not need a second init process.
entrypoint=/usr/local/bin/dockerd-entrypoint.sh
test "$(grep -Fc "find /run /var/run -iname 'docker*.pid' -delete || :" "$entrypoint")" = 1
sed -i "/find \/run \/var\/run -iname 'docker\*.pid' -delete || :/c\\
    /opt/xe/runtime/cleanup-docker-pid.sh" "$entrypoint"
grep -Fq '/opt/xe/runtime/cleanup-docker-pid.sh' "$entrypoint"
test "$(grep -Fc 'set -- docker-init -- "$@"' "$entrypoint")" = 1
sed -i 's/set -- docker-init -- "\$@"/: # docker-init is the launcher image entrypoint/' "$entrypoint"
/bin/sh -n "$entrypoint"
