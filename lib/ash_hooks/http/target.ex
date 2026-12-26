# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Http.Target do
  @moduledoc false
  # The shared pinning substrate both HTTP adapters consume: resolve the
  # hostname ONCE through Ssrf (every answer public, or inside an egress
  # destination's enrolled private ranges), and connect to the
  # VALIDATED address; TLS names the ORIGINAL host (SNI + RFC 6125
  # check), the host header carries the original host:port. This is what
  # closes the DNS-rebinding TOCTOU: validation and connection share one
  # resolution.

  @spec resolve(String.t(), keyword()) ::
          {:ok,
           %{
             uri: URI.t(),
             address: :inet.ip_address(),
             host: String.t(),
             port: :inet.port_number()
           }}
          | {:error, atom()}
  def resolve(url, opts) do
    case address_resolution(url, opts) do
      {:ok, %{uri: uri, addresses: [address | _]}} ->
        resolved_target(uri, address, opts)

      {:error, :unsafe} ->
        {:error, :unsafe_destination}

      # the adapter contract keeps ONE umbrella atom for DNS failure; the
      # resolver's nxdomain/resolve_timeout distinction belongs to the
      # send-time preflight, not the adapter seam
      {:error, _dns_error} ->
        {:error, :unresolved_host}
    end
  end

  # Delivery supplies the validated result for this exact URL. The other
  # entry points resolve their target here.
  defp address_resolution(url, opts) do
    case opts[:delivery_resolution] do
      {^url, %{uri: %URI{}, addresses: [_ | _]} = resolution} ->
        {:ok, resolution}

      _other ->
        # Only Egress enrollment supplies ranges; webhook delivery stays public.
        ranges = opts[:egress] && opts[:private_ranges]

        cond do
          ranges -> AshHooks.Ssrf.resolve_within(url, ranges, opts)
          opts[:validate_destination] == false -> bypass(url, opts)
          true -> AshHooks.Ssrf.resolve_public(url, opts)
        end
    end
  end

  defp resolved_target(uri, address, opts) do
    with {:ok, port} <- connect_port(uri, address, opts) do
      if deadline_expired?(opts) do
        {:error, :timeout}
      else
        {:ok, %{uri: uri, address: address, host: String.downcase(uri.host), port: port}}
      end
    end
  end

  defp connect_port(uri, address, opts) do
    fixture_port = opts[:egress] && opts[:fixture_port]

    if fixture_port do
      fixture_connect_port(address, fixture_port)
    else
      {:ok, uri.port || default_port(uri.scheme)}
    end
  end

  if Mix.env() == :test do
    defp fixture_connect_port({127, 0, 0, 1}, port), do: {:ok, port}
  end

  defp fixture_connect_port(_address, _port), do: {:error, :unsafe_destination}

  # Test seam ONLY (loopback listeners): the SSRF obligation lives in the
  # driver's send-time check; adapter resolution is defense-in-depth.
  defp bypass(url, opts) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        case lookup(host, opts) do
          {:ok, address} -> {:ok, %{uri: uri, addresses: [address]}}
          {:error, reason} -> {:error, reason}
        end

      _other ->
        {:error, :unsafe}
    end
  end

  defp lookup(host, opts) do
    # uri.host arrives bracketless (URI.new strips IPv6 brackets), so no
    # unwrapping happens here
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, literal} -> {:ok, literal}
      {:error, _} -> bounded_lookup(host, opts)
    end
  end

  # the bypass returns the raw lookup result; the outer case folds any
  # failure into the adapter's unresolved_host umbrella
  defp bounded_lookup(host, opts) do
    :inet.getaddr(String.to_charlist(host), :inet, remaining_timeout(opts))
  end

  defp deadline_expired?(opts), do: remaining_timeout(opts) == 0

  defp remaining_timeout(opts) do
    case opts[:deadline] do
      nil -> 2_000
      deadline -> max(deadline - System.monotonic_time(:millisecond), 0)
    end
  end

  @spec default_port(String.t()) :: :inet.port_number()
  def default_port("https"), do: 443
  def default_port(_http), do: 80

  @spec host_header(String.t(), :inet.port_number(), String.t()) :: String.t()
  def host_header(host, 443, "https"), do: authority_host(host)
  def host_header(host, 80, "http"), do: authority_host(host)

  def host_header(host, port, _) do
    "#{authority_host(host)}:#{port}"
  end

  defp authority_host(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  # TLS names the ORIGINAL host; a literal-IP destination has no name to
  # verify (SNI disabled, chain validation kept).
  #
  # `cacerts/1` allows a caller to supply a trust store: the
  # default is UNCHANGED (the OTP CA store), but a caller (adapter opts
  # `[cacerts: der_list]`, threaded from the worker's `:http_opts`) can pin
  # a private CA bundle, which is also how the test suite drives CA-verified
  # loopback sessions against committed local fixtures.
  @spec ssl_options(String.t(), list() | nil) :: keyword()
  def ssl_options(host, cacerts \\ nil) do
    base = [verify: :verify_peer, cacerts: cacerts || :public_key.cacerts_get(), depth: 3]

    if ip_literal?(host) do
      Keyword.put(base, :server_name_indication, :disable)
    else
      Keyword.merge(base,
        server_name_indication: String.to_charlist(host),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      )
    end
  end

  @spec ip_literal?(String.t()) :: boolean()
  def ip_literal?(host) do
    bare = host |> String.replace("[", "") |> String.replace("]", "")
    match?({:ok, _}, :inet.parse_address(String.to_charlist(bare)))
  end
end
