# Build the relay into one executable, then keep only what runs it.
FROM dart:stable AS build
WORKDIR /src
COPY pubspec.yaml ./
RUN dart pub get
COPY relay.dart ./
RUN dart compile exe relay.dart -o /src/relay

# The image that runs the relay also runs the projects it is handed. A run that
# happens here costs about a second; the same run on a machine that has to start
# first costs twenty. The Dart SDK is copied out of the image the relay was
# built in, so nothing is downloaded when a project arrives.
FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates bash coreutils util-linux libstdc++6 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/lib/dart /usr/lib/dart
ENV PATH=/usr/lib/dart/bin:/usr/local/bin:/usr/bin:/bin
# The packages a project is likely to import are resolved once, here, so the
# `dart pub get` inside a run reads them from disk instead of the network.
COPY warm_pubspec.yaml /tmp/warm/pubspec.yaml
RUN cd /tmp/warm \
    && PUB_CACHE=/opt/pub-cache dart pub get \
    && cd / \
    && rm -rf /tmp/warm \
    && chmod -R a+rX /opt/pub-cache
WORKDIR /app
COPY --from=build /src/relay /app/relay
# Render sets PORT; the relay reads it and falls back to 8080.
ENV PORT=8080
# A project runs in this container, as another user, with a heap ceiling and a
# time limit. GITHUB_TOKEN is still what dispatches a run when this is false.
ENV EXEC_LOCAL=true
ENV DART_BIN=/usr/lib/dart/bin/dart
ENV PUB_CACHE=/opt/pub-cache
EXPOSE 8080
CMD ["/app/relay"]
