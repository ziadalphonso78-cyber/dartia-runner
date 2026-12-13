# Build the relay into one executable, then keep only what runs it.
FROM dart:stable AS build
WORKDIR /src
COPY pubspec.yaml ./
RUN dart pub get
COPY relay.dart ./
RUN dart compile exe relay.dart -o /src/relay

FROM debian:bookworm-slim
# The relay speaks to api.github.com over HTTPS, so it needs root certificates.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /src/relay /app/relay
# Render sets PORT; the relay reads it and falls back to 8080.
ENV PORT=8080
EXPOSE 8080
CMD ["/app/relay"]
