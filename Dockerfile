# Build for the host architecture; the Linux host still supplies DVB drivers.
FROM debian:13-slim AS builder
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl cmake g++ make \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /build
RUN curl --fail --location --retry 3 \
      https://api.github.com/repos/catalinii/minisatip/tarball/473810204decb19b328daa1f5e93dfdef9b7f3d4 \
      --output source.tar.gz \
 && printf '%s  source.tar.gz\n' \
      4c90f4f7ab4ad1d1d51fe5ae1cd89e65e2adc88bf133cf30927045563dfe7bfc \
      | sha256sum -c - \
 && mkdir source \
 && tar -xzf source.tar.gz --strip-components=1 -C source \
 && cmake -S source -B output -DCMAKE_BUILD_TYPE=Release \
      -DVERSION_STRING=v2.0.226~4738102 \
      -DNETCVCLIENT=OFF -DSRT=OFF -DDVBCSA=OFF -DDVBCA=OFF \
      -DDDCI=OFF -DCXX23=OFF -DBUILD_TESTING=OFF \
 && cmake --build output --parallel 2

FROM debian:13-slim
LABEL org.opencontainers.image.title="Linux DVB stream producer" \
      org.opencontainers.image.description="Headless DVB scanning and RTSP streaming" \
      org.opencontainers.image.vendor="local" \
      tv.minisatip.source="https://github.com/catalinii/minisatip" \
      tv.minisatip.revision="473810204decb19b328daa1f5e93dfdef9b7f3d4"
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 dvb-tools dtv-scan-tables libstdc++6 libgcc-s1 \
 && rm -rf /var/lib/apt/lists/* \
 && install -d -m 0755 -o 10001 -g 10001 /var/lib/tv-stream /opt/tv-stream
COPY --from=builder /build/output/minisatip /usr/local/bin/minisatip
COPY --from=builder /build/source/COPYING /usr/share/doc/minisatip/COPYING
COPY --from=builder /build/source/html /usr/share/minisatip/html
COPY producer/tv_producer.py /opt/tv-stream/tv_producer.py
WORKDIR /opt/tv-stream
USER 10001:10001
EXPOSE 8554/tcp
ENTRYPOINT ["python3", "/opt/tv-stream/tv_producer.py"]
CMD ["run", "--binary", "/usr/local/bin/minisatip", "--port", "8554", "--bind", "0.0.0.0", "--cache-dir", "/var/lib/tv-stream"]
