# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Inbound.MemberDelivery do
  @moduledoc false

  alias AshHooks.Errors.Unknown.KeyUnavailable
  alias AshHooks.Inbound.{VerifiedMember, VerifiedRouting, VerifiedSubject}
  alias AshHooks.Ingress.BatchResult
  alias AshHooks.Provider.{Scheme, VerifiedFacts}
  alias AshHooks.{RemoteKeyProfile, RepoBinding}

  def deadline(inbound, started) do
    System.convert_time_unit(started, :native, :millisecond) + inbound.admission_timeout_ms
  end

  def remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  # A host callback or a connection checkout can outlive a database statement
  # timeout. The caller owns the worker and keeps its last confirmed checkpoint.
  def run(resources, deadline, operation) do
    owner = self()
    reply = Process.alias()
    binding = RepoBinding.capture_child(resources, nil)

    {pid, monitor} =
      spawn_monitor(fn -> run_owned(owner, reply, binding, operation) end)

    result = await(reply, pid, monitor, deadline, {:error, KeyUnavailable.exception([])})
    Process.unalias(reply)
    result
  end

  defp run_owned(owner, reply, binding, operation) do
    runner = self()
    spawn(fn -> guard_owner(owner, runner, reply) end)

    receive do
      {^reply, :guarded} -> :ok
    end

    with :ok <- RepoBinding.install_child(binding) do
      result =
        operation.(fn committed, pending ->
          send(
            reply,
            {reply, :progress,
             {:ok, BatchResult.add(committed, :dependency_unavailable, pending)}}
          )
        end)

      send(reply, {reply, :result, result})
    end
  catch
    _, _ -> :ok
  end

  defp guard_owner(owner, runner, reply) do
    owner_ref = Process.monitor(owner)
    runner_ref = Process.monitor(runner)
    send(runner, {reply, :guarded})

    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> Process.exit(runner, :kill)
      {:DOWN, ^runner_ref, :process, ^runner, _reason} -> :ok
    end
  end

  defp await(reply, pid, monitor, deadline, last) do
    receive do
      {^reply, :progress, result} ->
        await(reply, pid, monitor, deadline, result)

      {^reply, :result, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        last
    after
      remaining(deadline) ->
        expire(reply, pid, monitor, deadline, last)
    end
  end

  defp expire(_reply, nil, _monitor, _deadline, last), do: last

  defp expire(reply, pid, monitor, deadline, last) do
    Process.unalias(reply)
    Process.exit(pid, :kill)
    Process.demonitor(monitor, [:flush])
    # Consume replies already queued before alias invalidation.
    await(reply, nil, monitor, deadline, last)
  end

  def input(inbound, decoded) do
    {:members, limit} = inbound.delivery
    {kind, field} = VerifiedRouting.member_coverage(inbound.provider)

    with {:ok, input} <- array(decoded, field),
         true <- length(input) in 1..limit,
         true <- Enum.all?(input, &is_map/1) do
      {:ok, input, kind}
    else
      _ -> malformed()
    end
  end

  def project(inbound, decoded, {input, kind}, facts, route) do
    with {:ok, projected} when is_list(projected) <-
           inbound.provider.verified_members(decoded, facts, route),
         {:ok, ordered} <- ordered(projected, length(input)) do
      collect(input, ordered, kind)
    else
      _ -> malformed()
    end
  catch
    kind, _reason when kind in [:error, :throw] -> malformed()
  end

  defp array(input, nil) when is_list(input), do: {:ok, input}
  defp array(decoded, field) when is_map(decoded), do: array(Map.get(decoded, field), nil)
  defp array(_decoded, _field), do: malformed()

  defp ordered(projected, count) do
    if length(projected) == count and Enum.all?(projected, &is_struct(&1, VerifiedMember)) do
      ordered = Enum.sort_by(projected, & &1.index)

      if Enum.map(ordered, & &1.index) === Enum.to_list(0..(count - 1)),
        do: {:ok, ordered},
        else: malformed()
    else
      malformed()
    end
  end

  defp collect(input, projections, kind) do
    Enum.zip(input, projections)
    |> Enum.reduce_while({:ok, []}, fn {object, projection}, {:ok, acc} ->
      case member(object, projection, kind) do
        {:ok, member} -> {:cont, {:ok, [member | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp member(object, %VerifiedMember{subject: %VerifiedSubject{kind: kind}} = projection, kind)
       when is_map(object) do
    fields = projection.stable_fields

    with true <- RemoteKeyProfile.identifier?(projection.subject.id, 256),
         true <- valid_topic?(projection.topic),
         true <- VerifiedFacts.valid?(projection.facts),
         true <- is_list(fields) and fields != [],
         payload = Map.take(object, fields),
         true <- map_size(payload) == length(fields),
         {:ok, digest} <- Scheme.payload_identity(payload) do
      {:ok, %{projection: projection, payload: payload, digest: digest}}
    else
      _ -> malformed()
    end
  end

  defp member(_object, _projection, _kind), do: malformed()

  defp valid_topic?(nil), do: true
  defp valid_topic?(topic), do: RemoteKeyProfile.identifier?(topic, 256)

  def identity(enrollment, digest) do
    {:ok, scoped} = Scheme.payload_identity([enrollment, digest])
    "member-sha256:v1:" <> scoped
  end

  defp malformed, do: {:error, :malformed_payload}
end
