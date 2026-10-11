ARG ELIXIR_VERSION=1.17.2
ARG OTP_VERSION=27.0.1
ARG DEBIAN_VERSION=bookworm-20240701-slim

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${DEBIAN_VERSION}"

# ==============================================================================
# ETAPA 1: Builder
# ==============================================================================
FROM ${BUILDER_IMAGE} AS builder

RUN apt-get update -y && apt-get install -y build-essential git \
    && apt-get clean && rm -f /var/lib/apt/lists/*_*

WORKDIR /app

RUN mix local.hex --force && \
    mix local.rebar --force

ENV MIX_ENV="prod"

# 1. Dependencias
COPY mix.exs mix.lock* ./
RUN mix deps.get --only $MIX_ENV

# 2. Configuración
COPY config config/
RUN mix deps.compile

# 3. Código fuente
COPY lib lib/

# 4. Compilar y generar la release autónoma
RUN mix compile
RUN mix release

# ==============================================================================
# ETAPA 2: Runner (Imagen final de producción)
# ==============================================================================
FROM ${RUNNER_IMAGE}

RUN apt-get update -y && apt-get install -y libstdc++6 openssl libncurses5 locales curl \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR /app

# Directorio de datos para WAL de Raft con permisos para nobody
RUN mkdir -p /var/lib/ra && chown -R nobody:root /var/lib/ra /app
VOLUME ["/var/lib/ra"]

ENV MIX_ENV="prod"

# Copiamos la release generada para :levantar_vuelo
COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/levantar_vuelo ./

USER nobody

# Ejecutable canónico de la release
CMD ["/app/bin/levantar_vuelo", "start"]
