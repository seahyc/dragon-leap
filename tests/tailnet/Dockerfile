# Test image for the two-node integration run. Binaries and the repo are bind-mounted at run
# time, so this image never needs rebuilding when the code changes.
FROM alpine:latest
RUN apk add --no-cache bash python3 iptables ip6tables iproute2 ca-certificates curl bind-tools iputils
