FROM ubuntu:24.04 AS build
RUN apt-get update && apt-get install -y --no-install-recommends g++-13 cmake ninja-build
ENV CC=gcc-13 CXX=g++-13
WORKDIR /src
COPY CMakeLists.txt .
COPY apps apps
COPY src src
COPY include include
RUN cmake -S . -B /build -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DPLANCK_NATIVE=OFF -DPLANCK_BUILD_TESTS=OFF -DPLANCK_BUILD_CAPI=OFF \
    -DPLANCK_BUILD_BENCH=OFF && cmake --build /build --parallel 3 \
    --target planck-state-audit planck-checkpoint planck-replay

FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends libstdc++6 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /build/apps/planck-state-audit /build/apps/planck-checkpoint /build/apps/planck-replay /usr/local/bin/
USER 10001:10001
ENTRYPOINT ["/usr/local/bin/planck-state-audit"]
CMD ["--help"]
