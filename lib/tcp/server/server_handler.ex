defmodule Modbux.Tcp.Server.Handler do
  @moduledoc """
  A worker for each Modbus Client, handles Client requests.
  """
  alias Modbux.Tcp.Server.Handler
  alias Modbux.Model.Shared
  alias Modbux.Tcp
  use GenServer, restart: :temporary
  require Logger

  defstruct model_pid: nil,
            parent_pid: nil,
            socket: nil,
            buffer: <<>>,
            exceptions: false

  @spec start_link([...]) :: :ignore | {:error, any} | {:ok, pid}
  def start_link([socket, model_pid, parent_pid, exceptions]) do
    GenServer.start_link(__MODULE__, [socket, model_pid, parent_pid, exceptions])
  end

  def init([socket, model_pid, parent_pid, exceptions]) do
    {:ok, %Handler{model_pid: model_pid, socket: socket, parent_pid: parent_pid, exceptions: exceptions}}
  end

  def handle_info({:tcp, socket, data}, state) do
    Logger.debug("(#{__MODULE__}) Received: #{inspect(data, base: :hex)} ")

    # A tcp packet may carry several requests or just a fragment of one,
    # incomplete bytes are kept in the buffer until the next packet.
    {requests, buffer} = Tcp.split_adus(state.buffer <> data)
    Enum.each(requests, fn request -> attend_request(socket, request, state) end)
    {:noreply, %Handler{state | buffer: buffer}}
  end

  def handle_info({:tcp_closed, _socket}, state) do
    Logger.debug("(#{__MODULE__}) Socket closed")
    {:stop, :normal, state}
  end

  def handle_info({:tcp_error, socket, reason}, state) do
    Logger.error("(#{__MODULE__}) TCP error: #{reason}")
    :gen_tcp.close(socket)
    {:stop, :normal, state}
  end

  def handle_info(:timeout, state) do
    Logger.debug("(#{__MODULE__}) timeout")
    :gen_tcp.close(state.socket)
    {:stop, :normal, state}
  end

  def terminate(:normal, _state), do: nil

  def terminate(reason, state) do
    Logger.error("(#{__MODULE__}) Error: #{inspect(reason)}")
    :gen_tcp.close(state.socket)
  end

  defp attend_request(socket, request, state) do
    {cmd, transid} = Tcp.parse_req(request)
    Logger.debug("(#{__MODULE__}) Received Modbux request: #{inspect({cmd, transid})}")

    case Shared.apply(state.model_pid, cmd) do
      {:ok, values} ->
        Logger.debug("(#{__MODULE__}) msg send")
        resp = Tcp.pack_res(cmd, values, transid)
        if !is_nil(state.parent_pid), do: notify(state.parent_pid, cmd)
        send_answer(socket, resp, cmd, transid)

      {:error, reason} ->
        Logger.debug("(#{__MODULE__}) An error has occurred: #{reason}")

        if state.exceptions and reason == :eaddr,
          do: send_answer(socket, illegal_address_exception(request), cmd, transid)

      nil ->
        Logger.debug("(#{__MODULE__}) Message for another slave")
    end
  end

  # The client may be gone by the time its answer is sent: the failure is logged and the handler
  # stops normally when the {:tcp_closed, socket} message arrives.
  defp send_answer(socket, answer, cmd, transid) do
    case :gen_tcp.send(socket, answer) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "(#{__MODULE__}) could not send the answer, reason: #{inspect(reason)}, cmd: #{inspect(cmd)}, transid: #{transid}, answer: #{inspect(answer, base: :hex)}"
        )
    end
  end

  # Exception answer (code 2, illegal data address) to the function code of the request.
  defp illegal_address_exception(
         <<transid::16, _protocol_id::16, _length::16, unit, function_code, _::binary>>
       ) do
    Tcp.wrap(<<unit, function_code + 0x80, 2>>, transid)
  end

  defp notify(pid, cmd) do
    send(pid, {:modbus_tcp, {:server_request, cmd}})
  end
end
