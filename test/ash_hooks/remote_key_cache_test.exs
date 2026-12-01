# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.RemoteKeyReceiver do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1]

  @fixture "test/fixtures/tls/"

  def start do
    {:ok, owner} = Agent.start(fn -> nil end)

    {:ok, listener} =
      :ssl.listen(0,
        certfile: String.to_charlist(@fixture <> "server-both-san.pem"),
        keyfile: String.to_charlist(@fixture <> "server.key"),
        ip: {127, 0, 0, 1},
        active: false,
        mode: :binary
      )

    {:ok, {_, port}} = :ssl.sockname(listener)
    peer = spawn(fn -> accept(listener, owner) end)

    on_exit(fn ->
      :ssl.close(listener)
      Process.exit(peer, :kill)
      Agent.stop(owner)
    end)

    %{owner: owner, origin: "https://localhost:#{port}"}
  end

  def bind(%{owner: owner}) do
    test = self()
    Agent.update(owner, fn _ -> test end)
  end

  def ca do
    [{:Certificate, der, :not_encrypted}] =
      :public_key.pem_decode(File.read!(@fixture <> "local-ca.pem"))

    der
  end

  def reply(peer, body, opts \\ []) do
    send(peer, {:reply, body, opts})
  end

  def key(kid) do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)

    {%{"kid" => kid, "kty" => "OKP", "crv" => "Ed25519", "x" => encode(public)}, private}
  end

  def encode_jwks(keys), do: Jason.encode!(%{"keys" => keys})
  def encode(bytes), do: Base.url_encode64(bytes, padding: false)

  def eventually(check, left \\ 500)
  def eventually(check, 0), do: check.()

  def eventually(check, left) do
    if check.() do
      true
    else
      Process.sleep(5)
      eventually(check, left - 5)
    end
  end

  defp accept(listener, owner) do
    case :ssl.transport_accept(listener) do
      {:ok, socket} ->
        peer = spawn_link(fn -> receive_socket(owner) end)
        :ok = :ssl.controlling_process(socket, peer)
        send(peer, {:socket, socket})
        accept(listener, owner)

      {:error, :closed} ->
        :ok
    end
  end

  defp receive_socket(owner) do
    receive do
      {:socket, socket} -> serve(socket, Agent.get(owner, & &1))
    end
  end

  defp serve(socket, owner) do
    with {:ok, socket} <- :ssl.handshake(socket, 2_000),
         {:ok, headers} <- read_head(socket, "") do
      send(owner, {:jwks_request, self(), headers})

      receive do
        {:reply, body, opts} -> write(socket, body, opts)
      after
        2_000 -> :ok
      end

      :ssl.close(socket)
    end
  end

  defp read_head(socket, bytes) do
    if :binary.match(bytes, "\r\n\r\n") == :nomatch do
      with {:ok, chunk} <- :ssl.recv(socket, 0, 2_000),
           do: read_head(socket, bytes <> chunk)
    else
      {:ok, bytes}
    end
  end

  defp write(socket, body, opts) do
    headers = for {name, value} <- opts[:headers] || [], do: [name, ": ", value, "\r\n"]

    :ssl.send(socket, [
      "HTTP/1.1 ",
      opts[:status] || "200 OK",
      "\r\ncontent-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n",
      headers,
      "\r\n",
      body
    ])
  end
end

defmodule AshHooks.RemoteKeyCacheTest do
  use ExUnit.Case, async: false

  alias AshHooks.Custody.PublicKey
  alias AshHooks.RemoteKeyProfile
  alias AshHooks.Test.RemoteKeyReceiver, as: Receiver
  alias AshHooks.VerificationKeys.Cache

  setup do
    receiver = Receiver.start()
    Receiver.bind(receiver)
    %{origin: receiver.origin}
  end

  test "distinct cold misses coalesce and suppressed rotation stays retryable", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)
    {current, _} = Receiver.key("current")
    {rotation, _} = Receiver.key("rotation")

    first = Task.async(fn -> lookup(profile, "current") end)
    assert_receive {:jwks_request, peer, headers}, 1_000
    assert headers =~ "GET /jwks?set=publisher HTTP/1.1\r\n"
    assert String.downcase(headers) =~ "host: localhost:"
    refute headers =~ "cookie:"
    refute headers =~ "authorization:"

    other = Task.async(fn -> lookup(profile, "rotation") end)
    assert Receiver.eventually(fn -> waiter_count() == 2 end)
    refute_receive {:jwks_request, _, _}, 10
    Receiver.reply(peer, Receiver.encode_jwks([current]))
    assert {:ok, %PublicKey{kind: :ed25519}} = Task.await(first)
    assert {:error, :invalid_signature} = Task.await(other)

    failed = Task.async(fn -> lookup(profile, "rotation") end)
    assert_receive {:jwks_request, peer, _}, 1_000
    Receiver.reply(peer, "", status: "503 Service Unavailable")
    assert {:error, :key_unavailable} = Task.await(failed)
    assert {:error, :key_unavailable} = lookup(profile, "rotation")
    assert {:ok, %PublicKey{}} = lookup(profile, "current")
    refute_receive {:jwks_request, _, _}, 30

    await_rate_window()
    refreshed = Task.async(fn -> lookup(profile, "rotation") end)
    assert_receive {:jwks_request, peer, _}, 1_000
    Receiver.reply(peer, Receiver.encode_jwks([current, rotation]))
    assert {:ok, %PublicKey{}} = Task.await(refreshed)
    assert {:ok, %PublicKey{}} = lookup(profile, "rotation")
  end

  test "absent cache, invalidation in flight, and admission limits fail retryably", ctx do
    profile = profile(ctx)
    assert {:error, :key_unavailable} = lookup(profile, "old")

    start_supervised!({Cache, [max_flights: 1, max_waiters: 1]})
    flight = Task.async(fn -> lookup(profile, "old") end)
    assert_receive {:jwks_request, peer, _}, 1_000

    assert {:error, :key_unavailable} = lookup(profile, "other")
    assert {:error, :key_unavailable} = lookup(%{profile | url: ctx.origin <> "/other"}, "old")
    assert {:error, :key_unavailable} = lookup(%{profile | authority: "other"}, "old")
    assert :ok = Cache.invalidate(profile.authority, profile.trust_revision)
    Receiver.reply(peer, Receiver.encode_jwks([]))
    assert {:error, :key_unavailable} = Task.await(flight)

    new = %{profile | trust_revision: 2}
    refreshed = Task.async(fn -> Cache.warm(new) end)
    assert_receive {:jwks_request, peer, _}, 1_000
    Receiver.reply(peer, Receiver.encode_jwks([]))
    assert :ok = Task.await(refreshed)
    refute_receive {:jwks_request, _, _}, 20
  end

  test "cache startup refuses limits above the ceiling or below one" do
    for {limit, value} <- [max_entries: 0, max_flights: 9] do
      assert {:error, {%ArgumentError{message: message}, _}} =
               GenServer.start(Cache, [{limit, value}])

      assert message == "invalid verification key cache limit #{limit}"
    end
  end

  test "expired lookups fail before sending and again on dequeue", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)
    selector = {"current", :ed25519}
    deadline = System.monotonic_time(:millisecond) - 1

    assert {:error, :key_unavailable} =
             Cache.lookup(profile, profile.url, nil, selector, deadline)

    # A request sent before its deadline may wait in the server mailbox past it.
    resource = {RemoteKeyProfile.namespace(profile), profile.url, nil}

    assert {:error, :key_unavailable} =
             GenServer.call(Cache, {:lookup, resource, profile, selector, deadline})

    assert %{entries: %{}, flights: %{}, starts: %{}} = :sys.get_state(Cache)
    refute_received {:jwks_request, _, _}
  end

  test "entry and byte limits evict warmed resources", ctx do
    start_supervised!({Cache, [max_entries: 1, max_bytes: 5_000]})
    {jwk, _} = Receiver.key("key")
    first = profile(ctx)
    second = %{first | authority: "next", url: ctx.origin <> "/next"}
    large = %{first | authority: "large", url: ctx.origin <> "/large"}

    assert :ok = warm(first, Receiver.encode_jwks([jwk]))
    assert :ok = warm(second, Receiver.encode_jwks([jwk]))
    assert map_size(:sys.get_state(Cache).entries) == 1

    flight = Task.async(fn -> lookup(first, "key") end)
    assert_receive {:jwks_request, peer, "GET /jwks?" <> _}, 1_000
    Receiver.reply(peer, Receiver.encode_jwks([jwk]))
    assert {:ok, %PublicKey{}} = Task.await(flight)

    keys =
      for i <- 1..32, do: %{jwk | "kid" => String.duplicate("x", 125) <> Integer.to_string(i)}

    assert :ok = warm(large, Receiver.encode_jwks(keys))

    refute Enum.any?(:sys.get_state(Cache).entries, fn {{{authority, _, _}, _, _}, _} ->
             authority == "large"
           end)
  end

  test "shorter publisher freshness triggers proactive refresh and hard expiry", ctx do
    start_supervised!({Cache, []})
    profile = %{profile(ctx) | freshness_ms: 10_000}
    {jwk, _} = Receiver.key("key")

    assert :ok =
             warm(profile, Receiver.encode_jwks([jwk]), headers: [{"Cache-Control", "max-age=5"}])

    assert_receive {:jwks_request, peer, _}, 5_000
    assert {:ok, %PublicKey{}} = lookup(profile, "key")
    Receiver.reply(peer, "", status: "503 Service Unavailable")

    assert Receiver.eventually(fn -> :sys.get_state(Cache).flights == %{} end)
    entry = :sys.get_state(Cache).entries |> Map.values() |> hd()
    Process.sleep(max(entry.expires - System.monotonic_time(:millisecond), 0) + 1)
    assert {:error, :key_unavailable} = lookup(profile, "key")
  end

  test "fetch refuses redirects, malformed material, oversized bytes and a slow peer", ctx do
    start_supervised!({Cache, []})

    for {authority, body, opts} <- [
          {"redirect", "",
           [status: "302 Found", headers: [{"location", ctx.origin <> "/wrong"}]]},
          {"malformed", "{", []},
          {"oversized", String.duplicate("x", 1_025), []},
          {"headers", "{}", [headers: [{"x-large", String.duplicate("x", 16_384)}]]}
        ] do
      profile = %{profile(ctx) | authority: authority, max_response_bytes: 1_024}
      assert {:error, :key_unavailable} = warm(profile, body, opts)
    end

    profile = %{profile(ctx) | authority: "slow", timeout_ms: 400}
    flight = Task.async(fn -> lookup(profile, "key") end)
    assert_receive {:jwks_request, peer, _}, 1_000
    assert {:error, :key_unavailable} = Task.await(flight, 1_000)
    Receiver.reply(peer, Receiver.encode_jwks([]))
    refute_receive {:jwks_request, _, _}, 20
  end

  test "no-store responses satisfy current waiters without caching bytes", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)
    assert :ok = warm(profile, Receiver.encode_jwks([]), headers: [{"cache-control", "no-store"}])
    assert :sys.get_state(Cache).entries == %{}
  end

  test "production DNS policy refuses loopback before the receiver sees TLS HTTP", ctx do
    start_supervised!({Cache, []})
    profile = %{profile(ctx) | allow_loopback?: false}
    assert {:error, :key_unavailable} = Cache.warm(profile)
    refute_receive {:jwks_request, _, _}, 20
  end

  test "the default TLS trust store refuses the receiver's private CA", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)

    assert {:error, :key_unavailable} = Cache.warm(%{profile | tls_cacerts: []})
    assert :sys.get_state(Cache).entries == %{}
    refute_received {:jwks_request, _, _}

    assert :ok = warm(profile, Receiver.encode_jwks([]))
    assert map_size(:sys.get_state(Cache).entries) == 1
  end

  test "known kid with a different pinned algorithm refuses without a fetch", ctx do
    start_supervised!({Cache, []})
    profile = %{profile(ctx) | algorithms: [:ed25519, :rsa_pkcs1_sha256]}
    {jwk, _} = Receiver.key("current")
    assert :ok = warm(profile, Receiver.encode_jwks([jwk]))

    assert {:error, :algorithm_mismatch} =
             Cache.lookup(
               profile,
               profile.url,
               nil,
               {"current", :rsa_pkcs1_sha256},
               System.monotonic_time(:millisecond) + 1_000
             )

    refute_receive {:jwks_request, _, _}, 20
  end

  test "refuses reuse of a cached kid for different key material", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)
    {original, _} = Receiver.key("current")
    {replacement, _} = Receiver.key("current")
    assert :ok = warm(profile, Receiver.encode_jwks([original]))

    flight = Task.async(fn -> lookup(profile, "missing") end)
    assert_receive {:jwks_request, peer, _}, 1_000
    Receiver.reply(peer, Receiver.encode_jwks([replacement]))
    assert {:error, :key_unavailable} = Task.await(flight)
    assert {:ok, %PublicKey{key: original_key}} = lookup(profile, "current")
    assert Receiver.encode(original_key) == original["x"]
  end

  test "origin expiry and Age can make a valid response immediately uncacheable", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)

    for {id, headers} <- [
          {"expired", [{"expires", "Thu, 01 Jan 1970 00:00:00 GMT"}]},
          {"invalid-date", [{"expires", "invalid"}]},
          {"short-date", [{"expires", "0"}]},
          {"ambiguous", [{"expires", "0"}, {"expires", "1"}]},
          {"aged", [{"cache-control", "max-age=2"}, {"age", "3"}]}
        ] do
      assert :ok = warm(%{profile | authority: id}, Receiver.encode_jwks([]), headers: headers)
      assert :sys.get_state(Cache).entries == %{}
    end
  end

  test "invalid max-age is uncacheable and other directives preserve no-store", ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)

    for {authority, value} <- [
          {"invalid", "max-age=5x"},
          {"overlong", "max-age=12345678901"},
          {"other-directive", "no-store, private"}
        ] do
      assert :ok =
               warm(%{profile | authority: authority}, Receiver.encode_jwks([]),
                 headers: [{"cache-control", value}]
               )

      assert :sys.get_state(Cache).entries == %{}
    end
  end

  test "a killed flight replies with uncertainty and a late result cannot populate its revision",
       ctx do
    start_supervised!({Cache, []})
    profile = profile(ctx)
    task = Task.async(fn -> lookup(profile, "current") end)
    assert_receive {:jwks_request, peer, _}, 1_000
    [{resource, flight}] = Map.to_list(:sys.get_state(Cache).flights)
    Process.exit(flight.pid, :kill)
    assert {:error, :key_unavailable} = Task.await(task)
    Receiver.reply(peer, Receiver.encode_jwks([]))
    send(Cache, {:fetched, resource, flight.id, {:ok, %{}, 300_000}})
    assert :sys.get_state(Cache).entries == %{}
  end

  defp await_rate_window do
    assert Receiver.eventually(
             fn ->
               time = System.monotonic_time(:millisecond)
               starts = :sys.get_state(Cache).starts |> Map.values() |> List.flatten()
               Enum.all?(starts, &(&1 <= time - 1_000))
             end,
             1_100
           )
  end

  defp waiter_count do
    :sys.get_state(Cache).flights
    |> Map.values()
    |> Enum.map(&length(&1.waiters))
    |> Enum.sum()
  end

  defp lookup(profile, kid) do
    Cache.lookup(
      profile,
      profile.url,
      nil,
      {kid, :ed25519},
      System.monotonic_time(:millisecond) + profile.timeout_ms
    )
  end

  defp warm(profile, body, opts \\ []) do
    flight = Task.async(fn -> Cache.warm(profile) end)
    assert_receive {:jwks_request, peer, _}, 1_000
    Receiver.reply(peer, body, opts)
    Task.await(flight)
  end

  defp profile(ctx) do
    %RemoteKeyProfile{
      name: :publisher,
      authority: "publisher",
      trust_revision: 1,
      url: ctx.origin <> "/jwks?set=publisher",
      issuer: "publisher",
      audience: "deployment",
      algorithms: [:ed25519],
      allow_loopback?: true,
      tls_cacerts: [Receiver.ca()]
    }
  end
end
