FROM scratch
COPY --chmod=755 busybox /bin/busybox
COPY --chmod=755 ld-musl-aarch64.so.1 /lib/ld-musl-aarch64.so.1

# The guest BusyBox has nc and wget but no httpd. Serve the mounted file
# for both the container health check and the request through the relay.
COPY <<'EOF' /serve.sh
while true; do
    {
        printf 'HTTP/1.0 200 OK\r\nContent-Length: %s\r\nConnection: close\r\n\r\n' "$(/bin/busybox wc -c < /www/index.html)"
        /bin/busybox cat /www/index.html
    } | /bin/busybox nc -l -p 8080 || true
done
EOF
ENTRYPOINT ["/bin/busybox", "sh", "-e", "/serve.sh"]
