defmodule Modbux.Tcp.Client do
  @moduledoc """
  API for Modbus TCP Client.
  """
  alias Modbux.Tcp.Client
  alias Modbux.{Helper, Request, Response}
  alias Modbux.Tcp
  use GenServer, restart: :permanent, shutdown: 500
  require Logger

  @timeout 2000
  @port 502
  @ip {0, 0, 0, 0}
  @active false
  @to 2000

  defstruct ip: nil,
            tcp_port: nil,
            socket: nil,
            timeout: @to,
            active: false,
            transid: 0,
            status: nil,
            d_pid: nil,
            msg_len: 0,
            pending_msg: %{},
            cmd: nil,
            expected_transid: nil,
            buffer: <<>>

  @type client_option ::
          {:ip, {byte(), byte(), byte(), byte()}}
          | {:active, boolean}
          | {:tcp_port, non_neg_integer}
          | {:timeout, non_neg_integer | :infinity}

  @doc """
  Starts a Modbus TCP Client process.

  The following options are available:

    * `ip` - is the internet address of the desired Modbux TCP Server.
    * `tcp_port` - is the desired Modbux TCP Server tcp port number.
    * `timeout` - is the connection timeout, and in passive mode the time a whole answer
        has to arrive within (see `confirmation/2`).
    * `active` - (`true` or `false`) specifies whether data is received as
        messages (mailbox) or by calling `confirmation/1` each time `request/2` is called.

    The messages (when active mode is true) have the following form:

    `{:modbus_tcp, cmd, values}`

  ## Example

  ```elixir
  Modbux.Tcp.Client.start_link(ip: {10,77,0,2}, port: 502, timeout: 2000, active: true)
  ```
  """
  def start_link(params, opts \\ []) do
    GenServer.start_link(__MODULE__, params, opts)
  end

  @doc """
  Stops the Client.
  """
  def stop(pid) do
    GenServer.stop(pid)
  end

  @doc """
  Gets the state of the Client.
  """
  def state(pid) do
    GenServer.call(pid, :state)
  end

  @doc """
  Configure the Client (`status` must be `:closed`).

  The following options are available:

  * `ip` - is the internet address of the desired Modbux TCP Server.
  * `tcp_port` - is the Modbux TCP Server tcp port number .
  * `timeout` - is the connection timeout, and in passive mode the time a whole answer
       has to arrive within (see `confirmation/2`).
  * `active` - (`true` or `false`) specifies whether data is received as
       messages (mailbox) or by calling `confirmation/1` each time `request/2` is called.
  """
  def configure(pid, params) do
    GenServer.call(pid, {:configure, params})
  end

  @doc """
  Connect the Client to a Server.
  """
  def connect(pid) do
    GenServer.call(pid, :connect)
  end

  @doc """
  Close the tcp port of the Client.
  """
  def close(pid) do
    GenServer.call(pid, :close)
  end

  @doc """
  Send a request to Modbux TCP Server.

  `cmd` is a 4 elements tuple, as follows:
    - `{:rc, slave, address, count}` read `count` coils.
    - `{:ri, slave, address, count}` read `count` inputs.
    - `{:rhr, slave, address, count}` read `count` holding registers.
    - `{:rir, slave, address, count}` read `count` input registers.
    - `{:fc, slave, address, value}` force single coil.
    - `{:phr, slave, address, value}` preset single holding register.
    - `{:fc, slave, address, values}` force multiple coils.
    - `{:phr, slave, address, values}` preset multiple holding registers.

  `call_timeout` is the `GenServer.call/3` timeout (5000 ms by default).
  """
  def request(pid, cmd, call_timeout \\ 5000) do
    GenServer.call(pid, {:request, cmd}, call_timeout)
  end

  @doc """
  In passive mode (active: false), reads the confirmation of the connected Modbux Server.

  The whole answer has to arrive within the client's `timeout`. It returns:

    * `{:ok, values}` - the values of a read request.
    * `:ok` - a write request was confirmed.
    * `{:error, reason}` - a Modbus exception answer (`:efun`, `:eaddr`, `:einval`, `:edevice`,
      `:ack`, `:sbusy`, `:nack`, `:ememp`, `:error`, `:egpath`, `:egtarg`, or `:exception` for an
      unknown code), `:bad_frame` for an answer that does not match the request, `:timeout`,
      `:closed`, `:no_request` when there is no request waiting for its answer, or a socket error.
    * `:error` - the client is in active mode, where answers arrive as messages instead.

  Only a socket error or a stream that is out of step (a header length outside 2..254) closes
  the socket. A protocol id other than Modbus (0) is logged and the answer is decoded, as in 0.3.13. After a timeout the bytes already received are kept, so a late answer does not put the
  next one out of step.

  `call_timeout` is the `GenServer.call/3` timeout (5000 ms by default); when the client's
  `timeout` is longer, pass a longer `call_timeout`.
  """
  def confirmation(pid, call_timeout \\ 5000) do
    GenServer.call(pid, :confirmation, call_timeout)
  end

  @doc """
  In passive mode (active: false), flushed the pending messages.
  """
  def flush(pid) do
    GenServer.call(pid, :flush)
  end

  # callbacks
  def init(args) do
    port = args[:tcp_port] || @port
    ip = args[:ip] || @ip
    timeout = args[:timeout] || @timeout
    status = :closed

    active =
      if args[:active] == nil do
        @active
      else
        args[:active]
      end

    state = %Client{ip: ip, tcp_port: port, timeout: timeout, status: status, active: active}
    {:ok, state}
  end

  def handle_call(:state, from, state) do
    Logger.debug("(#{__MODULE__}, :state) from: #{inspect(from)}")
    {:reply, state, state}
  end

  def handle_call({:configure, args}, _from, state) do
    case state.status do
      :closed ->
        port = args[:tcp_port] || state.tcp_port
        ip = args[:ip] || state.ip
        timeout = args[:timeout] || state.timeout
        d_pid = args[:d_pid] || state.d_pid

        active =
          if args[:active] == nil do
            state.active
          else
            args[:active]
          end

        new_state = %Client{state | ip: ip, tcp_port: port, timeout: timeout, active: active, d_pid: d_pid}
        {:reply, :ok, new_state}

      _ ->
        {:reply, :error, state}
    end
  end

  def handle_call(:connect, {from, _ref}, state) do
    Logger.debug("(#{__MODULE__}, :connect) #{inspect(state.ip)}:#{state.tcp_port}, from: #{inspect(from)}")

    case :gen_tcp.connect(
           state.ip,
           state.tcp_port,
           [:binary, packet: :raw, active: state.active],
           state.timeout
         ) do
      {:ok, socket} ->
        ctrl_pid =
          if state.d_pid == nil do
            from
          else
            state.d_pid
          end

        # state
        new_state = %Client{state | socket: socket, status: :connected, d_pid: ctrl_pid}
        {:reply, :ok, new_state}

      {:error, reason} ->
        Logger.error("(#{__MODULE__}, :connect) reason #{inspect(reason)}")
        # state
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state) do
    if state.socket != nil do
      new_state = close_socket(state)
      {:reply, :ok, new_state}
    else
      Logger.error("(#{__MODULE__}, :close) No port to close")
      # state
      {:reply, {:error, :closed}, state}
    end
  end

  def handle_call({:request, cmd}, _from, state) do
    Logger.debug("(#{__MODULE__}, :request) cmd: #{inspect(cmd)}, transid: #{state.transid}")

    case state.status do
      :connected ->
        request = Tcp.pack_req(cmd, state.transid)

        case :gen_tcp.send(state.socket, request) do
          :ok ->
            {:reply, :ok, track_request(state, cmd)}

          {:error, :closed} ->
            new_state = close_socket(state)
            {:reply, {:error, :closed}, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      :closed ->
        {:reply, {:error, :closed}, state}
    end
  end

  # only in passive mode
  def handle_call(:confirmation, _from, %Client{active: true} = state) do
    {:reply, :error, state}
  end

  def handle_call(:confirmation, _from, %Client{status: :closed} = state) do
    {:reply, {:error, :closed}, state}
  end

  def handle_call(:confirmation, _from, %Client{cmd: nil} = state) do
    Logger.warning("(#{__MODULE__}, :confirmation) there is no request waiting for its answer")
    {:reply, {:error, :no_request}, state}
  end

  def handle_call(:confirmation, _from, state) do
    {reply, new_state} = await_answer(state, deadline(state.timeout))
    {:reply, reply, new_state}
  end

  def handle_call(:flush, _from, state) do
    new_state = %Client{state | pending_msg: %{}}
    {:reply, {:ok, state.pending_msg}, new_state}
  end

  # only for active mode (active: true)
  def handle_info({:tcp, _port, response}, state) do
    Logger.debug("(#{__MODULE__}, :message_active) received: #{inspect(response, base: :hex)}")

    # A tcp packet may carry several responses or just a fragment of one,
    # incomplete bytes are kept in the buffer until the next packet.
    {responses, buffer} = Tcp.split_adus(state.buffer <> response)
    new_state = Enum.reduce(responses, %Client{state | buffer: buffer}, &process_response/2)
    {:noreply, new_state}
  end

  def handle_info({:tcp_closed, _port}, state) do
    Logger.info("(#{__MODULE__}, :tcp_close) Server closed the port")
    new_state = close_socket(state)
    {:noreply, new_state}
  end

  def handle_info(msg, state) do
    Logger.error("(#{__MODULE__}, :random_msg) msg: #{inspect(msg)}")
    {:noreply, state}
  end

  defp process_response(<<transid::16, protocol_id::16, _length::16, answer::binary>>, state) do
    log_protocol_id(protocol_id, transid, :message_active)

    case Map.fetch(state.pending_msg, transid) do
      :error ->
        Logger.warning("(#{__MODULE__}, :message_active) unknown transaction id: #{transid}")
        state

      {:ok, cmd} ->
        values = cmd |> decode_answer(answer) |> active_values()
        msg = {:modbus_tcp, cmd, values}
        send(state.d_pid, msg)
        new_pending_msg = Map.delete(state.pending_msg, transid)
        %Client{state | cmd: nil, pending_msg: new_pending_msg}
    end
  end

  # Active mode keeps its message shape: the values of a read, nil for a write, or {:error, reason}.
  defp active_values({:ok, values}), do: values
  defp active_values(:ok), do: nil
  defp active_values({:error, reason}), do: {:error, reason}

  defp track_request(%Client{active: true} = state, cmd) do
    pending_msg = Map.put(state.pending_msg, state.transid, cmd)
    %Client{state | cmd: cmd, pending_msg: pending_msg, transid: next_transid(state.transid)}
  end

  defp track_request(state, cmd) do
    %Client{state | cmd: cmd, expected_transid: state.transid, transid: next_transid(state.transid)}
  end

  defp next_transid(0xFFFF), do: 0
  defp next_transid(transid), do: transid + 1

  # Consumes frames from the buffer until the answer to the current request arrives, reading
  # from the socket while the deadline allows.
  defp await_answer(state, deadline) do
    case next_frame(state.buffer) do
      {:ok, transid, protocol_id, answer, rest} when transid == state.expected_transid ->
        log_protocol_id(protocol_id, transid, :confirmation)
        {decode_answer(state.cmd, answer), answered(state, rest)}

      {:ok, transid, _protocol_id, _answer, rest} ->
        Logger.debug(
          "(#{__MODULE__}, :confirmation) late answer discarded, transid: #{transid}, expected: #{state.expected_transid}"
        )

        await_answer(%Client{state | buffer: rest}, deadline)

      :incomplete ->
        receive_more(state, deadline)

      :out_of_step ->
        Logger.warning(
          "(#{__MODULE__}, :confirmation) MBAP length outside 2..254, the stream is out of step, closing the socket, cmd: #{inspect(state.cmd)}, header: #{inspect(binary_part(state.buffer, 0, 6), base: :hex)}"
        )

        {{:error, :bad_frame}, close_socket(state)}
    end
  end

  defp receive_more(state, deadline) do
    case :gen_tcp.recv(state.socket, 0, remaining(deadline)) do
      {:ok, data} ->
        await_answer(%Client{state | buffer: state.buffer <> data}, deadline)

      {:error, :timeout} ->
        Logger.warning(
          "(#{__MODULE__}, :confirmation) timeout after #{state.timeout} ms, cmd: #{inspect(state.cmd)}, transid: #{state.expected_transid}, buffered bytes: #{byte_size(state.buffer)}"
        )

        {{:error, :timeout}, state}

      {:error, reason} ->
        Logger.warning("(#{__MODULE__}, :confirmation) socket error: #{inspect(reason)}, closing the socket")
        {{:error, reason}, close_socket(state)}
    end
  end

  # The client timeout may be :infinity, as :gen_tcp accepts.
  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp answered(state, rest) do
    %Client{state | buffer: rest, cmd: nil, expected_transid: nil}
  end

  # Frames the buffer by its MBAP header (transaction id, protocol id, length). The length counts
  # the unit byte plus the PDU. A length outside 2..254 means the stream is out of step. The
  # protocol id is not checked here: 0.3.13 accepts devices that send one other than 0.
  defp next_frame(<<transid::16, protocol_id::16, length::16, answer::binary-size(length), tail::binary>>)
       when length in 2..254,
       do: {:ok, transid, protocol_id, answer, tail}

  defp next_frame(<<_header::32, length::16, _partial::binary>>) when length in 2..254, do: :incomplete
  defp next_frame(buffer) when byte_size(buffer) >= 6, do: :out_of_step
  defp next_frame(_buffer), do: :incomplete

  # A protocol id other than Modbus (0) is logged and the answer is still decoded, as in 0.3.13.
  defp log_protocol_id(0, _transid, _function), do: :ok

  defp log_protocol_id(protocol_id, transid, function) do
    Logger.warning(
      "(#{__MODULE__}, #{inspect(function)}) protocol id: #{protocol_id} is not Modbus (0), decoding the answer anyway, transid: #{transid}"
    )
  end

  # Validates the answer (unit byte plus PDU) against the request before decoding it.
  defp decode_answer(cmd, answer) do
    <<unit, function_code, request_data::binary>> = Request.pack(cmd)
    exception_code = function_code + 0x80

    case answer do
      <<^unit, ^exception_code, code>> ->
        {:error, Response.exception_reason(code)}

      <<^unit, ^function_code, data::binary>> ->
        decode_data(cmd, function_code, request_data, data)

      _ ->
        bad_frame(cmd, answer)
    end
  end

  # Reads: the byte count must be exactly the one the requested count needs.
  defp decode_data({_type, _unit, _address, count} = cmd, function_code, _request_data, data)
       when function_code in 1..4 and count > 0 do
    byte_count = answer_byte_count(function_code, count)

    case data do
      <<^byte_count, values::binary>> when byte_size(values) == byte_count ->
        {:ok, decode_values(function_code, count, values)}

      _ ->
        bad_frame(cmd, data)
    end
  end

  # FC 5 / 6 echo the request: address and value.
  defp decode_data(_cmd, function_code, request_data, request_data) when function_code in [5, 6], do: :ok

  # FC 15 / 16 echo the address and the count of the request.
  defp decode_data(_cmd, function_code, <<echo::binary-size(4), _values::binary>>, echo)
       when function_code in [15, 16],
       do: :ok

  defp decode_data(cmd, _function_code, _request_data, data), do: bad_frame(cmd, data)

  defp answer_byte_count(function_code, count) when function_code in [1, 2], do: Helper.byte_count(count)
  defp answer_byte_count(_function_code, count), do: 2 * count

  defp decode_values(function_code, count, values) when function_code in [1, 2],
    do: Helper.bin_to_bitlist(count, values)

  defp decode_values(_function_code, count, values), do: Helper.bin_to_reglist(count, values)

  defp bad_frame(cmd, data) do
    Logger.warning(
      "(#{__MODULE__}) answer does not match the request, cmd: #{inspect(cmd)}, data: #{inspect(data, base: :hex)}"
    )

    {:error, :bad_frame}
  end

  defp close_socket(state) do
    :ok = :gen_tcp.close(state.socket)

    new_state = %Client{
      state
      | socket: nil,
        status: :closed,
        buffer: <<>>,
        pending_msg: %{},
        cmd: nil,
        expected_transid: nil
    }

    new_state
  end
end
