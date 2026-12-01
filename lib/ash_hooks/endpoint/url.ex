# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Endpoint.Url do
  @moduledoc """
  An outbound webhook destination URL with registration-time validation.

  Input casting requires an HTTP or HTTPS scheme and a host, rejects known
  metadata hostnames, and rejects non-global literal IPv4 and IPv6 addresses,
  including mapped and compatible IPv6 forms. Consumer actions using this type
  apply the same validation as the package's endpoint actions.

  The `:schemes` constraint defaults to `[:https, :http]`. Set
  `constraints: [schemes: [:https]]` on an argument or attribute to
  require HTTPS. The endpoint extension supplies this constraint on its
  injected `url` attribute from `destination_schemes`.

  Hostname registration does not resolve DNS. The delivery runtime resolves
  and validates the destination at send time. Stored URLs remain readable
  after a change to the allowed schemes.
  """
  use Ash.Type

  @schemes [:https, :http]
  @invalid_schemes {:error, "must be a non-empty list of :http and :https"}

  @doc false
  @spec default_schemes() :: [:http | :https]
  def default_schemes, do: @schemes

  @doc false
  @spec validate_schemes(term()) :: {:ok, [:http | :https]} | {:error, String.t()}
  def validate_schemes([_ | _] = schemes) do
    if Enum.all?(schemes, &(&1 in @schemes)) do
      {:ok, schemes}
    else
      @invalid_schemes
    end
  end

  def validate_schemes(_other), do: @invalid_schemes

  @doc false
  @spec allowed_scheme?(term(), [:http | :https]) :: boolean()
  def allowed_scheme?(url, schemes) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme}} -> Enum.any?(schemes, &(Atom.to_string(&1) == scheme))
      {:error, _} -> false
    end
  end

  def allowed_scheme?(_other, _schemes), do: false

  @impl true
  def constraints do
    [
      schemes: [
        type: {:custom, __MODULE__, :validate_schemes, []},
        default: @schemes,
        doc: "Non-empty list of permitted URL schemes (:https and :http)."
      ]
    ]
  end

  @impl true
  def storage_type(_), do: :text

  @impl true
  def cast_input(nil, _constraints), do: {:ok, nil}

  def cast_input(value, constraints) when is_binary(value) do
    if AshHooks.Ssrf.registration_safe?(value) do
      cast_scheme(value, Keyword.get(constraints, :schemes, @schemes))
    else
      {:error,
       "is not a safe webhook destination: it must be an http(s) URL whose literal host is not a private, loopback, link-local or metadata address"}
    end
  end

  def cast_input(_value, _constraints), do: {:error, "must be a URL string"}

  defp cast_scheme(url, schemes) do
    if allowed_scheme?(url, schemes) do
      {:ok, url}
    else
      {:error, "URL scheme must be one of: #{Enum.join(schemes, ", ")}"}
    end
  end

  @impl true
  def cast_stored(nil, _constraints), do: {:ok, nil}

  def cast_stored(value, _constraints) when is_binary(value), do: {:ok, value}
  def cast_stored(_value, _constraints), do: {:error, "invalid stored url"}

  @impl true
  def dump_to_native(nil, _constraints), do: {:ok, nil}

  def dump_to_native(value, _constraints) when is_binary(value), do: {:ok, value}
  def dump_to_native(_value, _constraints), do: {:error, "invalid url"}
end
