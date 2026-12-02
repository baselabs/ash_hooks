# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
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

defmodule AshHooks.Test.RemoteJwsProvider do
  @moduledoc false

  use AshHooks.Provider,
    verify: [
      algorithm: :ed25519,
      signature: :jws_body,
      signed_timestamp: {{:body_field, "sent_at"}, 120, 10, 0}
    ]

  @impl true
  def handshake(_request), do: {:respond, 200, [], "legacy challenge"}

  @impl true
  def handle_event(type, payload) do
    if payload["retry"] == true and not Process.get(:remote_handler_ready, false),
      do: {:error, :retry, :requested_retry},
      else: super(type, payload)
  end
end

defmodule AshHooks.Test.RemotePolicyJwsProvider do
  @moduledoc false
  @behaviour AshHooks.Provider

  alias AshHooks.Provider.Scheme
  alias AshHooks.Test.RemoteJwsProvider

  @impl true
  def verification_key_selector(body, context) do
    with {:ok, {:kid, kid}} = selected <-
           RemoteJwsProvider.verification_key_selector(body, context) do
      case context.host_context do
        policy when is_function(policy, 1) -> policy.(kid)
        _ -> selected
      end
    end
  end

  @impl true
  def decode_payload(body, decoder) do
    Scheme.decode_payload(body, RemoteJwsProvider.__ash_hooks_scheme__(), decoder)
  end

  @impl true
  defdelegate remote_key_algorithm(), to: RemoteJwsProvider
  @impl true
  defdelegate verify_signature(body, context, key), to: RemoteJwsProvider
  @impl true
  defdelegate parse_event_type(payload), to: RemoteJwsProvider
  @impl true
  defdelegate handle_event(type, payload), to: RemoteJwsProvider
end

defmodule AshHooks.Test.RemoteKeyDomain do
  @moduledoc false
  use Ash.Domain, otp_app: nil, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end

defmodule AshHooks.Test.RemoteKeyResources do
  @moduledoc false

  alias AshHooks.Test.{
    RemoteJwsProvider,
    RemoteKeyDomain,
    RemoteKeyEnrollment,
    RemoteKeyReceiver,
    RemotePolicyJwsProvider
  }

  # Remote sources and ledgers share one transaction, so the SQLite fixtures use
  # a repository with write transactions enabled, on the suite's database.
  def start_sqlite_repo do
    repo = AshHooks.Test.RegistryRepo

    if Process.whereis(repo) do
      fn -> :ok end
    else
      previous = Application.get_env(:ash_hooks, repo)
      config = Application.fetch_env!(:ash_hooks, AshHooks.Test.Repo)
      Application.put_env(:ash_hooks, repo, config)
      {:ok, pid} = repo.start_link()
      Process.unlink(pid)
      fn -> stop_repo(pid, repo, previous) end
    end
  end

  defp stop_repo(pid, repo, previous) do
    Supervisor.stop(pid)
    restore_env(repo, previous)
  end

  defp restore_env(repo, nil), do: Application.delete_env(:ash_hooks, repo)
  defp restore_env(repo, previous), do: Application.put_env(:ash_hooks, repo, previous)

  def compile_pair(ledger, source, repo, layer, table, origin) do
    compile_ledger(ledger, repo, layer, table <> "_ledger", source, nil)
    compile_source(source, ledger, repo, layer, table <> "_source")
    drop(ledger)
    compile_ledger(ledger, repo, layer, table <> "_ledger", source, origin)
  end

  def compile_ledger(ledger, repo, layer, table, source, origin, declarations \\ :default) do
    extensions =
      if origin, do: [AshHooks, AshHooks.InboundDelivery], else: [AshHooks.InboundDelivery]

    compile(
      ledger,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(layer),
          extensions: unquote(extensions)

        unquote(storage(layer, table, repo))
        unquote(tenancy(source))

        attributes do
          timestamps()
        end

        inbound_delivery do
          retain_replay_identities :on
          record_provider_alias :on
        end

        actions do
          defaults [:read]

          update :expire_test_lease do
            accept [:lease_expires_at]
          end
        end

        unquote(webhooks(source, origin, declarations))
      end
    )
  end

  def compile_source(source, ledger, repo, layer, table, opts \\ []) do
    providers =
      Keyword.get(opts, :providers, publisher: RemoteJwsProvider, policy: RemotePolicyJwsProvider)

    compile(
      source,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: unquote(layer),
          extensions: [AshHooks.InboundSource]

        unquote(storage(layer, table, repo))
        unquote(tenancy(source))

        inbound_source do
          ledger unquote(ledger)
          providers unquote(providers)
          remote_verification unquote(Keyword.get(opts, :remote_verification, :on))
          unquote(opts[:settings])
        end

        actions do
          defaults [:read, create: [:source, :provider]]
        end
      end
    )
  end

  def compile_registry(registry, repo) do
    compile(
      registry,
      quote do
        use Ash.Resource,
          domain: RemoteKeyDomain,
          validate_domain_inclusion?: false,
          data_layer: AshSqlite.DataLayer,
          extensions: [AshHooks.KeyRegistry]

        unquote(storage(AshSqlite.DataLayer, "dsl_registry", repo))
        unquote(tenancy(registry))
      end
    )
  end

  def postgres_repo(resource, _operation) do
    repo = AshHooks.TestPostgres.Repo
    repo.put_dynamic_repo(Process.get({__MODULE__, resource}, repo))
    repo
  end

  def drop(module) do
    :code.purge(module)
    :code.delete(module)
  end

  defp compile(module, body) do
    {:module, ^module, _, _} = Module.create(module, body, Macro.Env.location(__ENV__))
    module
  end

  defp storage(layer, table, repo) do
    section = if layer == AshSqlite.DataLayer, do: :sqlite, else: :postgres

    {section, [],
     [
       [
         do:
           quote do
             table unquote(table)
             repo(unquote(Macro.escape(repo)))
           end
       ]
     ]}
  end

  defp tenancy(nil), do: nil

  defp tenancy(_source) do
    quote do
      attributes do
        attribute :tenant_id, :integer, allow_nil?: false
      end

      multitenancy do
        strategy :attribute
        attribute :tenant_id
      end
    end
  end

  defp webhooks(_source, nil, _declarations), do: nil

  defp webhooks(source, origin, declarations) do
    declarations = if declarations == :default, do: declaration(source), else: declarations

    values =
      if origin == :runtime do
        quote(do: enrollment(unquote(RemoteKeyEnrollment)))
      else
        quote do
          url unquote(origin <> "/keys")
          issuer "publisher"
          audience "deployment"
        end
      end

    quote do
      webhooks do
        remote_key_profile :publisher do
          unquote(values)
          authority "publisher"
          trust_revision 1
          algorithms [:ed25519, :ecdsa_p256_sha256]
          allow_loopback? true
          tls_cacerts unquote([RemoteKeyReceiver.ca()])
        end

        unquote(declarations)
      end
    end
  end

  defp declaration(nil) do
    quote do
      inbound :publisher do
        provider RemoteJwsProvider
        verification_keys {:remote, :publisher}
        replay_protection {:signed_timestamp, 30, 10, 40}
      end
    end
  end

  defp declaration(source) do
    quote do
      inbound :publisher do
        source_record unquote(source)
        verification_keys {:remote, :publisher}
        replay_protection :durable_identity
        source_binding :authenticated
      end

      inbound :pinned do
        provider RemoteJwsProvider
        source_record unquote(source)
        verification_keys {:remote, :publisher}
        replay_protection :durable_identity
        source_binding :authenticated
      end
    end
  end
end
