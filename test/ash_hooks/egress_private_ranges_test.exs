# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.EgressPrivateRangesTest do
  # async: false because the DNS cases add records to the VM's host table.
  use ExUnit.Case, async: false

  alias AshHooks.Egress
  alias AshHooks.Egress.{Destination, Error, Response}
  alias AshHooks.Http.Bounded

  @loopback ["127.0.0.1/32"]
  @v4 {127, 0, 0, 1}
  @v6 {0, 0, 0, 0, 0, 0, 0, 1}
  @public {8, 8, 8, 8}

  describe "enrollment" do
    test "private, loopback and unique-local ranges are stored as given" do
      for {url, ranges} <- [
            {"https://10.20.3.4/v1", ["10.20.0.0/16"]},
            {"https://172.31.255.255/", ["172.16.0.0/12"]},
            {"https://192.168.1.9/", ["10.0.0.0/8", "192.168.1.0/24"]},
            {"https://100.80.0.9/", ["100.64.0.0/11"]},
            {"https://127.0.0.1/", @loopback},
            {"https://[::1]/", ["::1/128"]},
            {"https://[fd12::5]/", ["fd12::/48"]},
            {"https://[::ffff:10.20.3.4]/", ["10.20.0.0/16"]},
            {"https://models.internal/", ["10.20.0.0/16", "fd12::/48"]}
          ] do
        assert {:ok, %Destination{validate_destination: true} = destination} =
                 Egress.destination(url, private_ranges: ranges)

        assert Map.fetch!(destination, :private_ranges) == ranges
      end
    end

    test "malformed ranges and ranges outside private space are refused" do
      for ranges <- [
            nil,
            [],
            "10.0.0.0/8",
            [:loopback],
            [""],
            ["10.0.0.0"],
            ["10.0.0.0/"],
            ["10.0.0.0/33"],
            ["10.0.0.0/08"],
            ["10.0.0.0/+8"],
            ["10.0.0.0/8/8"],
            ["10.0/8"],
            [" 10.0.0.0/8"],
            ["10.0.0.0/8\n"],
            ["10.20.0.1/16"],
            ["fd12::1/48"],
            ["fd12::%1/128"],
            [<<255, "/8">>],
            ["0.0.0.0/0"],
            ["0.0.0.0/32"],
            ["8.8.8.0/24"],
            ["10.0.0.0/7"],
            ["172.16.0.0/11"],
            ["100.0.0.0/9"],
            ["100.128.0.0/10"],
            ["169.254.0.0/16"],
            ["169.254.169.254/32"],
            ["224.0.0.0/4"],
            ["::/0"],
            ["::/128"],
            ["2606:4700::/32"],
            ["fe80::/10"],
            ["ff00::/8"],
            ["::ffff:10.0.0.0/8"],
            ["::ffff:10.0.0.0/104"],
            ["64:ff9b::/96"],
            ["10.0.0.0/8", "8.8.8.0/24"]
          ] do
        assert {:error, %Error{reason: :invalid_private_ranges, phase: :validate, sent: :none}} =
                 Egress.destination("https://models.internal/", private_ranges: ranges)
      end
    end

    test "ranges that reach a cloud metadata address are refused" do
      for range <- [
            "fc00::/7",
            "fd00::/8",
            "fd00:ec2::/32",
            "fd00:ec2::254/128",
            "fd20:ce::/48",
            "fd20:ce::254/128",
            "100.64.0.0/10",
            "100.100.100.0/24",
            "100.100.100.200/32"
          ] do
        assert {:error, %Error{reason: :invalid_private_ranges}} =
                 Egress.destination("https://models.internal/", private_ranges: [range])
      end

      for host <- ["metadata.google.internal", "METADATA.goog"] do
        assert {:error, %Error{reason: :unsafe_destination}} =
                 Egress.destination("https://#{host}/", private_ranges: ["10.0.0.0/8"])
      end
    end

    test "a literal address outside the ranges is refused, public ones included" do
      for url <- [
            "https://10.21.0.1/",
            "https://8.8.8.8/",
            "https://169.254.169.254/",
            "https://[fd13::1]/",
            "https://[::10.20.0.1]/",
            "https://[64:ff9b::10.20.0.1]/"
          ] do
        assert {:error, %Error{reason: :unsafe_destination, sent: :none}} =
                 Egress.destination(url, private_ranges: ["10.20.0.0/16", "fd12::/48"])
      end
    end

    test "plain HTTP needs the explicit flag, and the test bypass cannot be combined" do
      assert {:error, %Error{reason: :unsafe_destination}} =
               Egress.destination("http://127.0.0.1/", private_ranges: @loopback)

      assert {:ok, %Destination{scheme: "http", allow_http: true}} =
               Egress.destination("http://127.0.0.1/",
                 private_ranges: @loopback,
                 allow_http: true
               )

      assert {:error, %Error{reason: :invalid_options}} =
               Egress.destination("https://127.0.0.1/",
                 private_ranges: @loopback,
                 validate_destination: false
               )
    end
  end

  describe "sending" do
    test "a literal private destination receives the request over plain HTTP" do
      port = server(ok())
      destination = enroll("http://127.0.0.1:#{port}/v1", @loopback)

      assert {:ok, %Response{status: 200, body: "ok"}} =
               Egress.request(destination, :post, "/v1/chat", %{}, "prompt")

      assert_receive {:received, bytes}
      assert String.ends_with?(bytes, "\r\n\r\nprompt")
    end

    test "HTTPS keeps certificate checks against a private trust bundle" do
      port = tls_server()
      destination = enroll("https://127.0.0.1:#{port}/", @loopback)

      assert {:error, %Error{reason: :tls_failed, sent: :none}} =
               Egress.request(destination, :get, "/", %{}, nil)

      assert {:ok, %Response{status: 200, body: "ok"}} =
               Egress.request(destination, :get, "/", %{}, nil, cacerts: [der("local-ca.pem")])
    end

    test "a name with private and public answers is refused before any connection" do
      port = server(ok())

      for {name, answers} <- [
            {"private-first.egress.test", [@v4, @public]},
            {"public-first.egress.test", [@public, @v4]}
          ] do
        hosts(name, [@v4])
        destination = enroll("http://#{name}:#{port}/", @loopback)
        assert {:ok, %Response{status: 200}} = Egress.request(destination, :get, "/", %{}, nil)
        assert_receive {:received, _}

        # The same enrollment, after the name gains a public answer.
        hosts(name, answers)
        refused(destination)
      end
    end

    test "every IPv4 and IPv6 answer must be inside the ranges" do
      port = server(ok())
      name = "dual.egress.test"
      hosts(name, [@v4, @v6])
      url = "http://#{name}:#{port}/"

      refused(enroll(url, @loopback))
      refused(enroll(url, ["::1/128"]))
      refused(enroll(url, ["10.0.0.0/8", "fd12::/48"]))

      assert {:ok, %Response{status: 200}} =
               Egress.request(enroll(url, @loopback ++ ["::1/128"]), :get, "/", %{}, nil)

      assert_receive {:received, _}

      hosts(name, [{169, 254, 169, 254}])
      refused(enroll(url, @loopback))
    end

    test "a name with only an IPv6 answer is reached over IPv6" do
      port = server(ok(), @v6)
      hosts("v6.egress.test", [@v6])
      destination = enroll("http://v6.egress.test:#{port}/", ["::1/128"])
      assert {:ok, %Response{status: 200}} = Egress.request(destination, :get, "/", %{}, nil)
      assert_receive {:received, _}
    end

    test "resolution failures keep their reason" do
      destination = enroll("https://no-such-egress-test.invalid/", @loopback)

      assert {:error, %Error{reason: :unresolved_host, phase: :resolve, sent: :none}} =
               Egress.request(destination, :get, "/", %{}, nil)

      malformed = enroll("https://bad~host/", @loopback)

      assert {:error, %Error{reason: :unsafe_destination, phase: :resolve, sent: :none}} =
               Egress.request(malformed, :get, "/", %{}, nil)
    end

    test "a redirect is refused without contacting its target" do
      target = server(ok())

      for location <- ["http://127.0.0.1:#{target}/", "https://example.com/", "/same-origin"] do
        port = server("HTTP/1.1 307 Redirect\r\nlocation: #{location}\r\n\r\n")
        destination = enroll("http://127.0.0.1:#{port}/", @loopback)

        assert {:error, %Error{reason: :redirect_refused, status: 307, sent: :possible}} =
                 Egress.request(destination, :post, "/", %{}, "prompt")

        assert_receive {:received, _}
      end

      refute_receive {:received, _}, 30
    end

    test "request options cannot set, widen or remove the ranges" do
      port = server(ok())
      url = "http://127.0.0.1:#{port}/"
      hosts("options.egress.test", [@v4])
      name = "http://options.egress.test:#{port}/"

      {:ok, public_only} = Egress.destination(name, allow_http: true)
      narrow = enroll(name, ["10.0.0.0/8"])

      for destination <- [public_only, narrow],
          opts <- [[private_ranges: @loopback], [validate_destination: false]] do
        refused(destination, opts)
      end

      # The control proves the listener is reachable under a matching enrollment.
      assert {:ok, %Response{status: 200}} =
               Egress.request(enroll(url, @loopback), :get, "/", %{}, nil,
                 private_ranges: ["10.0.0.0/8"]
               )

      assert_receive {:received, _}
    end

    test "an edited stored destination cannot name space outside the private ranges" do
      port = server(ok())
      destination = enroll("http://127.0.0.1:#{port}/", @loopback)

      for ranges <- [["0.0.0.0/0"], [], "127.0.0.1/32"] do
        assert {:error, %Error{reason: :invalid_private_ranges, phase: :validate, sent: :none}} =
                 destination
                 |> Map.replace!(:private_ranges, ranges)
                 |> Egress.request(:get, "/", %{}, nil)
      end

      # The ranges still apply when the stored test bypass is set beside them.
      destination
      |> Map.replace!(:private_ranges, ["10.0.0.0/8"])
      |> Map.replace!(:validate_destination, false)
      |> refused()
    end

    test "a destination stored before the option existed keeps public validation" do
      hosts("stored.egress.test", [@v4])
      {:ok, destination} = Egress.destination("https://stored.egress.test/")
      refused(Map.delete(destination, :private_ranges))
    end

    test "webhook delivery transport ignores the option" do
      port = server(ok())

      assert {:error, :unsafe_destination} =
               Bounded.request(:get, "http://127.0.0.1:#{port}/", %{}, nil,
                 private_ranges: @loopback
               )

      refute_receive {:received, _}, 30
    end
  end

  defp enroll(url, ranges) do
    {:ok, destination} = Egress.destination(url, private_ranges: ranges, allow_http: true)
    destination
  end

  defp refused(destination, opts \\ []) do
    assert {:error, %Error{reason: :unsafe_destination, phase: :resolve, sent: :none}} =
             Egress.request(destination, :post, "/", %{}, "prompt", opts)

    refute_receive {:received, _}, 30
  end

  # Records in the VM's own resolver host table, so names resolve through the
  # same `:inet` lookup as production. Replaces any earlier answers.
  defp hosts(name, addresses) do
    lookup = :inet_db.res_option(:lookup)
    on_exit(fn -> restore_hosts(lookup) end)
    :ok = :inet_db.clear_hosts()
    :ok = :inet_db.set_lookup([:file])
    Enum.each(addresses, &(:ok = :inet_db.add_host(&1, [String.to_charlist(name)])))
  end

  defp restore_hosts(lookup) do
    :inet_db.clear_hosts()
    :inet_db.set_lookup(lookup)
  end

  defp ok, do: "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"

  defp server(response, ip \\ @v4) do
    parent = self()
    family = if ip == @v6, do: [:inet6], else: []
    {:ok, listener} = :gen_tcp.listen(0, family ++ [:binary, active: false, ip: ip])
    {:ok, port} = :inet.port(listener)
    pid = spawn(fn -> serve(listener, response, parent) end)

    on_exit(fn ->
      :gen_tcp.close(listener)
      Process.exit(pid, :kill)
    end)

    port
  end

  defp serve(listener, response, parent) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      case :gen_tcp.recv(socket, 0, 2_000) do
        {:ok, bytes} ->
          send(parent, {:received, bytes})
          :gen_tcp.send(socket, response)

        _closed ->
          send(parent, {:received, :connection_without_bytes})
      end

      :gen_tcp.close(socket)
      serve(listener, response, parent)
    end
  end

  defp tls_server do
    {:ok, listener} =
      :ssl.listen(0,
        certfile: ~c"test/fixtures/tls/server-both-san.pem",
        keyfile: ~c"test/fixtures/tls/server.key",
        ip: @v4,
        active: false,
        mode: :binary
      )

    {:ok, {_, port}} = :ssl.sockname(listener)
    pid = spawn(fn -> serve_tls(listener) end)

    on_exit(fn ->
      :ssl.close(listener)
      Process.exit(pid, :kill)
    end)

    port
  end

  defp serve_tls(listener) do
    with {:ok, socket} <- :ssl.transport_accept(listener) do
      with {:ok, tls} <- :ssl.handshake(socket, 3_000) do
        :ssl.recv(tls, 0, 3_000)
        :ssl.send(tls, ok())
        :ssl.close(tls)
      end

      serve_tls(listener)
    end
  end

  defp der(file) do
    [{:Certificate, der, :not_encrypted}] =
      :public_key.pem_decode(File.read!("test/fixtures/tls/" <> file))

    der
  end
end
