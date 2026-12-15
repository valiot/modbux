defmodule ModbuxTcpClientTest do
  use ExUnit.Case
  import ExUnit.CaptureLog
  alias Modbux.Tcp
  alias Modbux.Tcp.{Client, Server}

  test "test Client (connection, stop, configuration)" do
    model = %{80 => %{{:c, 20818} => 0, {:c, 20819} => 1, {:hr, 20817} => 0}}
    {:ok, spid} = Server.start_link(model: model, port: 2000)
    # The server opens its listener in handle_continue, which runs before any call is handled.
    Server.get_db(spid)
    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: 3000)
    state_cpid = Client.state(cpid)
    assert state_cpid != Client.configure(cpid, tcp_port: 2000)
    assert :ok == Client.connect(cpid)
    assert :error == Client.configure(cpid, active: false)
    assert :ok == Client.close(cpid)
    assert :ok == Client.stop(cpid)
  end

  test "test Client errors" do
    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: 50123)
    assert {:error, :econnrefused} == Client.connect(cpid)
    assert {:error, :closed} == Client.close(cpid)
  end

  # https://github.com/valiot/modbux/issues/14
  test "client handles two responses in a single tcp packet" do
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false])
    {:ok, port} = :inet.port(listen_socket)

    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: port, active: true)
    assert :ok == Client.connect(cpid)
    {:ok, server_socket} = :gen_tcp.accept(listen_socket)

    coils = [1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1]
    assert :ok == Client.request(cpid, {:ri, 0, 0, 16})
    assert :ok == Client.request(cpid, {:fc, 0, 16, 1})

    # Both responses (transid 0 and 1) arrive in the same tcp packet.
    response = Tcp.pack_res({:ri, 0, 0, 16}, coils, 0) <> Tcp.pack_res({:fc, 0, 16, 1}, nil, 1)
    :ok = :gen_tcp.send(server_socket, response)

    assert_receive {:modbus_tcp, {:ri, 0, 0, 16}, ^coils}, 1000
    assert_receive {:modbus_tcp, {:fc, 0, 16, 1}, nil}, 1000

    assert :ok == Client.stop(cpid)
    :gen_tcp.close(server_socket)
    :gen_tcp.close(listen_socket)
  end

  test "client discards pending requests when the socket is closed" do
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false])
    {:ok, port} = :inet.port(listen_socket)

    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: port, active: true)
    assert :ok == Client.connect(cpid)
    {:ok, server_socket} = :gen_tcp.accept(listen_socket)

    assert :ok == Client.request(cpid, {:rhr, 0x50, 20817, 1})
    assert :ok == Client.close(cpid)

    # Requests from a closed connection can never be answered.
    assert Client.state(cpid).pending_msg == %{}

    assert :ok == Client.stop(cpid)
    :gen_tcp.close(server_socket)
    :gen_tcp.close(listen_socket)
  end

  # https://github.com/valiot/modbux/issues/14
  test "client reassembles a response split across tcp packets" do
    # nodelay avoids Nagle coalescing the two fragments into a single tcp packet.
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, nodelay: true])
    {:ok, port} = :inet.port(listen_socket)

    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: port, active: true)
    assert :ok == Client.connect(cpid)
    {:ok, server_socket} = :gen_tcp.accept(listen_socket)

    assert :ok == Client.request(cpid, {:rhr, 0x50, 20817, 2})

    # The response (transid 0) arrives split in two tcp packets.
    response = Tcp.pack_res({:rhr, 0x50, 20817, 2}, [7, 9], 0)
    <<first::binary-size(4), second::binary>> = response
    :ok = :gen_tcp.send(server_socket, first)
    Process.sleep(50)
    :ok = :gen_tcp.send(server_socket, second)

    assert_receive {:modbus_tcp, {:rhr, 0x50, 20817, 2}, [7, 9]}, 1000

    assert :ok == Client.stop(cpid)
    :gen_tcp.close(server_socket)
    :gen_tcp.close(listen_socket)
  end

  describe "passive mode against a real peer" do
    test "an exception answer is returned as its reason and the next read succeeds" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 1})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, exception_frame(transid, 0x50, 0x83, 2))
      assert {:error, :eaddr} == Client.confirmation(cpid)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 1})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, Tcp.pack_res({:rhr, 0x50, 100, 1}, [42], transid))
      assert {:ok, [42]} == Client.confirmation(cpid)

      assert Process.alive?(cpid)
    end

    test "a client with an infinite timeout waits for the answer" do
      {cpid, peer} = connect_passive_client(timeout: :infinity)
      cmd = {:rhr, 0x50, 100, 1}

      assert :ok == Client.request(cpid, cmd)
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, Tcp.pack_res(cmd, [21], transid))

      assert {:ok, [21]} == Client.confirmation(cpid)
      assert Process.alive?(cpid)
    end

    test "a confirmation without a request waiting for its answer is :no_request" do
      {cpid, _peer} = connect_passive_client(timeout: 1000)

      assert {:error, :no_request} == Client.confirmation(cpid)
      assert :connected == Client.state(cpid).status
      assert Process.alive?(cpid)
    end

    test "an exception code outside the known ones is :exception" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rc, 0x50, 0, 3})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, exception_frame(transid, 0x50, 0x81, 0x40))
      assert {:error, :exception} == Client.confirmation(cpid)
      assert Process.alive?(cpid)
    end

    test "a late answer with another transaction id is discarded" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 2})
      transid = recv_request(peer)
      late = Tcp.pack_res({:rhr, 0x50, 100, 2}, [1, 1], transid + 7)
      right = Tcp.pack_res({:rhr, 0x50, 100, 2}, [5, 6], transid)
      :ok = :gen_tcp.send(peer, late <> right)

      assert {:ok, [5, 6]} == Client.confirmation(cpid)
      assert Process.alive?(cpid)
    end

    test "an answer cut by a timeout is completed by the next confirmation" do
      {cpid, peer} = connect_passive_client(timeout: 200)
      cmd = {:rhr, 0x50, 100, 2}

      assert :ok == Client.request(cpid, cmd)
      first_transid = recv_request(peer)
      <<head::binary-size(9), rest::binary>> = Tcp.pack_res(cmd, [3, 4], first_transid)
      :ok = :gen_tcp.send(peer, head)
      assert {:error, :timeout} == Client.confirmation(cpid)
      assert :connected == Client.state(cpid).status

      assert :ok == Client.request(cpid, cmd)
      second_transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, rest <> Tcp.pack_res(cmd, [7, 8], second_transid))
      assert {:ok, [7, 8]} == Client.confirmation(cpid)

      assert :ok == Client.request(cpid, cmd)
      third_transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, Tcp.pack_res(cmd, [9, 10], third_transid))
      assert {:ok, [9, 10]} == Client.confirmation(cpid)

      assert Process.alive?(cpid)
    end

    test "a second confirmation after a timeout completes the same answer" do
      {cpid, peer} = connect_passive_client(timeout: 200)
      cmd = {:rhr, 0x50, 100, 1}

      assert :ok == Client.request(cpid, cmd)
      transid = recv_request(peer)
      <<head::binary-size(8), rest::binary>> = Tcp.pack_res(cmd, [11], transid)
      :ok = :gen_tcp.send(peer, head)
      assert {:error, :timeout} == Client.confirmation(cpid)

      :ok = :gen_tcp.send(peer, rest)
      assert {:ok, [11]} == Client.confirmation(cpid)
      assert Process.alive?(cpid)
    end

    test "a protocol id other than 0 is logged and the answer is decoded, as in 0.3.13" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 1})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, <<transid::16, 9::16, 5::16, 0x50, 3, 2, 0, 1>>)

      log = capture_log(fn -> assert {:ok, [1]} == Client.confirmation(cpid) end)
      assert log =~ "protocol id: 9"
      assert :connected == Client.state(cpid).status
    end

    test "a header length out of range closes the socket" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 1})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, <<transid::16, 0::16, 0xFFFF::16, 0x50, 3, 2, 0, 1>>)

      assert {:error, :bad_frame} == Client.confirmation(cpid)
      assert :closed == Client.state(cpid).status
      assert {:error, :closed} == :gen_tcp.recv(peer, 0, 1000)
      assert {:error, :closed} == Client.request(cpid, {:rhr, 0x50, 100, 1})
      assert Process.alive?(cpid)
    end

    test "a coil answer shorter than the requested count is a bad frame" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rc, 0x50, 0, 10})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, <<transid::16, 0::16, 4::16, 0x50, 1, 1, 0xFF>>)

      assert {:error, :bad_frame} == Client.confirmation(cpid)
      assert :connected == Client.state(cpid).status
      assert Process.alive?(cpid)
    end

    test "a register answer shorter than the requested count is a bad frame" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 2})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, <<transid::16, 0::16, 5::16, 0x50, 3, 2, 0, 7>>)

      assert {:error, :bad_frame} == Client.confirmation(cpid)
      assert Process.alive?(cpid)
    end

    test "a byte count that disagrees with the data is a bad frame" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      assert :ok == Client.request(cpid, {:rhr, 0x50, 100, 1})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, <<transid::16, 0::16, 6::16, 0x50, 3, 2, 0, 7, 0>>)

      assert {:error, :bad_frame} == Client.confirmation(cpid)
      assert Process.alive?(cpid)
    end

    test "an answer from another unit or function is a bad frame" do
      {cpid, peer} = connect_passive_client(timeout: 1000)
      cmd = {:rhr, 0x50, 100, 1}

      assert :ok == Client.request(cpid, cmd)
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, Tcp.pack_res({:rhr, 0x51, 100, 1}, [1], transid))
      assert {:error, :bad_frame} == Client.confirmation(cpid)

      assert :ok == Client.request(cpid, cmd)
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, Tcp.pack_res({:rir, 0x50, 100, 1}, [1], transid))
      assert {:error, :bad_frame} == Client.confirmation(cpid)

      assert :ok == Client.request(cpid, cmd)
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, exception_frame(transid, 0x50, 0x84, 2))
      assert {:error, :bad_frame} == Client.confirmation(cpid)

      assert Process.alive?(cpid)
    end

    test "a write echo that does not match the request is a bad frame" do
      {cpid, peer} = connect_passive_client(timeout: 1000)

      echoes = [
        {{:fc, 0x50, 10, 1}, {:fc, 0x50, 10, 0}},
        {{:phr, 0x50, 10, 300}, {:phr, 0x50, 11, 300}},
        {{:fc, 0x50, 10, [1, 0, 1]}, {:fc, 0x50, 10, [1, 0]}},
        {{:phr, 0x50, 10, [1, 2]}, {:phr, 0x50, 12, [1, 2]}}
      ]

      for {cmd, echoed_cmd} <- echoes do
        assert :ok == Client.request(cpid, cmd)
        transid = recv_request(peer)
        :ok = :gen_tcp.send(peer, Tcp.pack_res(echoed_cmd, nil, transid))
        assert {:error, :bad_frame} == Client.confirmation(cpid), "echo for #{inspect(cmd)}"
      end

      assert Process.alive?(cpid)
    end

    test "request/3 and confirmation/2 use the given call timeout" do
      {cpid, peer} = connect_passive_client(timeout: 500)
      cmd = {:rhr, 0x50, 100, 1}

      assert :ok == Client.request(cpid, cmd, 1000)
      _transid = recv_request(peer)

      # The peer stays silent: the client waits its 500 ms, longer than the 50 ms call timeout.
      assert {:timeout, {GenServer, :call, [^cpid, :confirmation, 50]}} =
               catch_exit(Client.confirmation(cpid, 50))

      # The client is still waiting, so the request call times out too.
      assert {:timeout, {GenServer, :call, [^cpid, {:request, ^cmd}, 50]}} =
               catch_exit(Client.request(cpid, cmd, 50))

      # A call timeout longer than the client's own lets the client answer.
      assert {:error, :timeout} == Client.confirmation(cpid, 2000)
      assert Process.alive?(cpid)
    end

    test "a call timeout longer than the client timeout waits for a slow peer" do
      {cpid, peer} = connect_passive_client(timeout: 1500)
      cmd = {:rhr, 0x50, 100, 1}
      test_pid = self()

      assert :ok == Client.request(cpid, cmd, 3000)
      transid = recv_request(peer)

      answer_later(peer, Tcp.pack_res(cmd, [77], transid), 300, test_pid)
      assert {:ok, [77]} == Client.confirmation(cpid, 3000)
      assert_receive :answered, 1000
      assert Process.alive?(cpid)
    end
  end

  describe "active mode against a real peer" do
    test "a malformed answer is delivered as a bad frame" do
      {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false])
      {:ok, port} = :inet.port(listen_socket)
      {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: port, active: true)
      assert :ok == Client.connect(cpid)
      {:ok, peer} = :gen_tcp.accept(listen_socket)

      assert :ok == Client.request(cpid, {:rc, 0x50, 0, 10})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, <<transid::16, 0::16, 4::16, 0x50, 1, 1, 0xFF>>)
      assert_receive {:modbus_tcp, {:rc, 0x50, 0, 10}, {:error, :bad_frame}}, 1000

      assert :ok == Client.request(cpid, {:rhr, 0x50, 0, 1})
      transid = recv_request(peer)
      :ok = :gen_tcp.send(peer, exception_frame(transid, 0x50, 0x83, 0x40))
      assert_receive {:modbus_tcp, {:rhr, 0x50, 0, 1}, {:error, :exception}}, 1000

      assert Process.alive?(cpid)
    end
  end

  defp connect_passive_client(opts) do
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, nodelay: true])
    {:ok, port} = :inet.port(listen_socket)
    {:ok, cpid} = Client.start_link([ip: {127, 0, 0, 1}, tcp_port: port] ++ opts)
    assert :ok == Client.connect(cpid)
    {:ok, peer} = :gen_tcp.accept(listen_socket)
    :gen_tcp.close(listen_socket)
    {cpid, peer}
  end

  # Reads one whole request on the peer side and returns its transaction id.
  defp recv_request(peer) do
    {:ok, <<transid::16, 0::16, length::16>>} = :gen_tcp.recv(peer, 6, 1000)
    {:ok, _unit_and_pdu} = :gen_tcp.recv(peer, length, 1000)
    transid
  end

  defp exception_frame(transid, unit, function_code, exception_code) do
    <<transid::16, 0::16, 3::16, unit, function_code, exception_code>>
  end

  defp answer_later(peer, answer, delay_ms, notify_pid) do
    spawn_link(fn ->
      Process.send_after(self(), :answer, delay_ms)

      receive do
        :answer ->
          :ok = :gen_tcp.send(peer, answer)
          send(notify_pid, :answered)
      end
    end)
  end
end
