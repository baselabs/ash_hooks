# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.HttpReceiver do
  @moduledoc false
  # OTP's real HTTP server, not a socket peer emulating canned HTTP. Each test
  # owns a listener; its handler reports the parsed request the server received.
  require Record
  Record.defrecordp(:request, :mod, Record.extract(:mod, from_lib: "inets/include/httpd.hrl"))

  alias AshHooks.Http.Bounded

  @tls_dir "test/fixtures/tls/"

  def url(response \\ []) do
    "http://localhost:#{start_for_test(response: response)}/hook"
  end

  def stalled_url do
    owner = self()

    url(
      before_reply: fn ->
        ref = Process.monitor(owner)

        receive do
          {:DOWN, ^ref, :process, ^owner, _reason} -> :ok
        end
      end
    )
  end

  def https_url do
    port =
      start_for_test(
        response: [],
        socket_type:
          {:ssl,
           [
             certfile: String.to_charlist(@tls_dir <> "server-both-san.pem"),
             keyfile: String.to_charlist(@tls_dir <> "server.key")
           ]}
      )

    "https://localhost:#{port}/hook"
  end

  def tls_opts do
    [{:Certificate, ca, _}] = :public_key.pem_decode(File.read!(@tls_dir <> "local-ca.pem"))
    [validate_destination: false, cacerts: [ca]]
  end

  # A consumer transport forwarding to a specific local receiver. Used where
  # the endpoint under test has a separate logical destination.
  def forward_to(url) do
    fn method, _destination, headers, body, opts ->
      Bounded.request(method, url, headers, body, Keyword.put(opts, :validate_destination, false))
    end
  end

  defp start_for_test(opts) do
    {server, port} = start(opts)
    ExUnit.Callbacks.on_exit(fn -> :inets.stop(:httpd, server) end)
    port
  end

  def start(opts \\ []) do
    config = [
      port: 0,
      bind_address: {127, 0, 0, 1},
      server_name: :erlang.pid_to_list(self()),
      server_root: String.to_charlist(Path.expand("test")),
      document_root: String.to_charlist(Path.expand("test")),
      modules: [__MODULE__],
      customize: __MODULE__
    ]

    {:ok, server} = :inets.start(:httpd, config ++ opts)
    port = server |> :httpd.info() |> Keyword.fetch!(:port)
    {server, port}
  end

  def unquote(:do)(info) do
    config = request(info, :config_db)
    owner = :httpd_util.lookup(config, :server_name) |> :erlang.list_to_pid()

    headers =
      Map.new(request(info, :parsed_header), fn {k, v} -> {to_string(k), to_string(v)} end)

    path = to_string(request(info, :request_uri))

    response = :httpd_util.lookup(config, :response, :status_path)
    reply(owner, info, path, headers, response)
  end

  defp reply(owner, info, path, headers, response) do
    send(
      owner,
      {:http_received,
       %{
         method: to_string(request(info, :method)),
         path: path,
         headers: headers,
         body: IO.iodata_to_binary(request(info, :entity_body))
       }}
    )

    response |> response_options(path) |> send_response()
  end

  defp response_options(:status_path, path) do
    status = path |> String.split("/") |> List.last() |> String.to_integer()
    [status: status, headers: [{"content-type", "text/plain"}, {"retry-after", "7"}]]
  end

  defp response_options(fun, path) when is_function(fun, 1), do: fun.(path)

  defp response_options(opts, _path), do: opts

  defp send_response(opts) do
    if before_reply = opts[:before_reply], do: before_reply.()

    status = Keyword.get(opts, :status, 200)
    body = Keyword.get(opts, :body, "ok")
    headers = opts |> Keyword.get(:headers, []) |> Enum.map(&header/1) |> without_default_type()
    framing = [code: status, content_length: Integer.to_charlist(byte_size(body))]

    {:proceed, [response: {:response, framing ++ headers, body}]}
  end

  # inets matches its own default headers by lower-case name, so names are
  # lowered here. A response that declares no content type sends none: the
  # empty placeholder keeps inets from adding text/html, and response_header/1
  # drops it before the response is written.
  defp header({name, value}) do
    {name |> String.downcase() |> String.to_charlist(), String.to_charlist(value)}
  end

  defp without_default_type(headers) do
    if List.keymember?(headers, ~c"content-type", 0),
      do: headers,
      else: [{~c"content-type", ~c""} | headers]
  end

  @doc false
  def response_default_headers, do: []

  @doc false
  def request_header(header), do: {true, header}

  @doc false
  def response_header({~c"content-type", ~c""}), do: false
  def response_header(header), do: {true, header}
end
