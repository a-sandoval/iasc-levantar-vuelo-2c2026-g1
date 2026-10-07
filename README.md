# Levantar Vuelo

TP de Arquitecturas Concurrentes (IASC), 2C 2026, grupo 1.

Sistema de reserva y compra de pasajes en ofertas por tiempo limitado, en Elixir/OTP.

## Estado actual

Setup inicial del proyecto:

- `LevantarVuelo.Vuelo`: un GenServer por vuelo, que guarda en memoria los asientos disponibles por tipo (ventana, pasillo, medio) y las reservas pendientes.
- Árbol de supervisión: un supervisor raíz y un `DynamicSupervisor` que arranca un `Vuelo` por cada vuelo publicado.

```
LevantarVuelo.Supervisor (one_for_one)
└── LevantarVuelo.VuelosSupervisor (DynamicSupervisor)
    ├── Vuelo
    └── ...   uno por vuelo
```

Todo el estado vive en memoria y corre en un solo nodo. Si un `Vuelo` se cae, el supervisor lo reinicia con los datos con los que se publicó y se pierden sus reservas.

## Requisitos

- Elixir 1.18 o superior, con Erlang/OTP.

## Cómo usarlo

Tests:

```bash
mix test
```

Consola interactiva:

```bash
iex -S mix
```

```elixir
alias LevantarVuelo.Vuelo

attrs = %{origen: "EZE", destino: "MAD", asientos: %{ventana: 1, pasillo: 1}}
{:ok, vuelo} = DynamicSupervisor.start_child(LevantarVuelo.VuelosSupervisor, {Vuelo, attrs})
{:ok, reserva} = Vuelo.reservar(vuelo, "ana")
Vuelo.estado(vuelo)
```
