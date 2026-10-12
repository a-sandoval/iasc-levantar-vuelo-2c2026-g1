defmodule LevantarVuelo.Web.VueloView do
  @moduledoc """
  Proyecciones de serialización para el recurso Vuelo.

  - `publico/1`  — expone solo datos públicos (sin compras ni idempotencias).
  - `completo/1` — expone todo salvo idempotencias (para el endpoint de reservas).
  """

  @doc "Serializa el vuelo sin compras ni idempotencias. Para endpoints públicos."
  def publico(vuelo) when is_struct(vuelo) do
    vuelo
    |> Map.from_struct()
    |> Map.drop([:compras, :idempotencias])
    |> serializar()
  end

  def publico(vuelo) when is_map(vuelo) do
    vuelo
    |> Map.drop([:compras, :idempotencias, "compras", "idempotencias"])
    |> serializar()
  end

  @doc "Serializa el vuelo incluyendo compras, sin idempotencias. Para el endpoint de reservas."
  def completo(vuelo) when is_struct(vuelo) do
    vuelo
    |> Map.from_struct()
    |> Map.delete(:idempotencias)
    |> serializar()
  end

  def completo(vuelo) when is_map(vuelo) do
    vuelo
    |> Map.drop([:idempotencias, "idempotencias"])
    |> serializar()
  end

  defp serializar(data) when is_map(data) do
    Map.new(data, fn {k, v} -> {to_string(k), serializar(v)} end)
  end

  defp serializar(data), do: data
end
