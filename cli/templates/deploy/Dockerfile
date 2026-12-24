@BUILD@@FRONTEND@FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils && rm -rf /var/lib/apt/lists/*
ARG ZIG_VERSION=0.17.1
ARG ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
RUN curl -fsSLo /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - && tar -xJf /tmp/zig.tar.xz -C /opt && rm /tmp/zig.tar.xz && ln -s "/opt/zig-x86_64-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig
WORKDIR /src
COPY . .
@FRAMEWORK@@COPYFRONTEND@RUN zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl --prefix /out

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
WORKDIR /app
COPY --from=build /out/bin/bazig-app /app/bazig-app
@PUBLIC@ENV APP_ENV=production APP_DEBUG=false APP_HOST=0.0.0.0 APP_PORT=8000 BAZIG_EPOLL_CONNECTIONS=1024 SESSION_SECURE_COOKIE=true
EXPOSE 8000
STOPSIGNAL SIGTERM
ENTRYPOINT ["/app/bazig-app"]
