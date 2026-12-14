defmodule ModbuxTcpServerTest do
  use ExUnit.Case
  alias Modbux.Tcp
  alias Modbux.Tcp.Server
  alias Modbux.Tcp.Client

  setup do
    RingLogger.attach()
  end

  test "Server (connection, stop, configuration)" do
    model = %{80 => %{{:c, 20818} => 0, {:c, 20819} => 1, {:hr, 20817} => 0, {:hr, 20818} => 0}}
    {:ok, spid} = Server.start_link(model: model, port: 2000)
    wait_for_listener(spid)
    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: 3000)
    state_cpid = Client.state(cpid)
    assert state_cpid != Client.configure(cpid, tcp_port: 2000)
    assert :ok == Client.connect(cpid)
    Modbux.Tcp.Client.request(cpid, {:rc, 0x50, 20818, 2})
    assert Modbux.Tcp.Client.confirmation(cpid) == {:ok, [0, 1]}
    Modbux.Tcp.Client.request(cpid, {:rhr, 0x50, 20817, 1})
    assert Modbux.Tcp.Client.confirmation(cpid) == {:ok, [0]}
    Modbux.Tcp.Client.request(cpid, {:phr, 0x50, 20817, [1, 1]})
    assert Modbux.Tcp.Client.confirmation(cpid) == :ok
    Modbux.Tcp.Client.request(cpid, {:rhr, 0x50, 20817, 2})
    assert Modbux.Tcp.Client.confirmation(cpid) == {:ok, [1, 1]}
    Modbux.Tcp.Client.request(cpid, {:rhr, 0x50, 20818, 1})
    assert Modbux.Tcp.Client.confirmation(cpid) == {:ok, [1]}
    assert :error == Client.configure(cpid, active: false)
    assert :ok == Client.close(cpid)
    assert :ok == Client.stop(cpid)
    refute_received {:modbus_tcp, {:server_request, {:rc, 0x50, 20818, 2}}}
  end

  test "Server close active ports" do
    :gen_tcp.listen(2000, [:binary, packet: :raw, active: true, reuseaddr: true])
    model = %{0x50 => %{{:c, 0x5152} => 0}}
    {:ok, s_pid} = Server.start_link(model: model, port: 2000)
    assert Process.alive?(s_pid)
  end

  test "Server notifies an DB update" do
    model = %{0x50 => %{{:c, 0x5152} => 0}}
    {:ok, spid} = Server.start_link(model: model, port: 2001, active: true)
    wait_for_listener(spid)
    {:ok, c_pid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: 2001)
    Client.connect(c_pid)
    Modbux.Tcp.Client.request(c_pid, {:rc, 0x50, 0x5152, 1})
    assert Modbux.Tcp.Client.confirmation(c_pid) == {:ok, [0]}
    assert_received {:modbus_tcp, {:server_request, {:rc, 80, 20818, 1}}}
  end

  # https://github.com/valiot/modbux/issues/14
  test "server handles two requests in a single tcp packet" do
    model = %{0x50 => %{{:c, 20818} => 1, {:hr, 20817} => 7}}
    {:ok, spid} = Server.start_link(model: model, port: 2010)
    wait_for_listener(spid)

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, 2010, [:binary, packet: :raw, active: false])

    # Both requests (transid 0 and 1) are sent in the same tcp packet.
    request = Tcp.pack_req({:rc, 0x50, 20818, 1}, 0) <> Tcp.pack_req({:rhr, 0x50, 20817, 1}, 1)
    :ok = :gen_tcp.send(socket, request)

    {:ok, resp1} = :gen_tcp.recv(socket, Tcp.res_len({:rc, 0x50, 20818, 1}), 1000)
    assert Tcp.parse_res({:rc, 0x50, 20818, 1}, resp1, 0) == [1]

    {:ok, resp2} = :gen_tcp.recv(socket, Tcp.res_len({:rhr, 0x50, 20817, 1}), 1000)
    assert Tcp.parse_res({:rhr, 0x50, 20817, 1}, resp2, 1) == [7]

    :gen_tcp.close(socket)
  end

  # https://github.com/valiot/modbux/issues/14
  test "server reassembles a request split across tcp packets" do
    model = %{0x50 => %{{:hr, 20817} => 7}}
    {:ok, spid} = Server.start_link(model: model, port: 2011)
    wait_for_listener(spid)

    # nodelay avoids Nagle coalescing the two fragments into a single tcp packet.
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, 2011, [:binary, packet: :raw, active: false, nodelay: true])

    # The request (transid 0) is sent split in two tcp packets.
    request = Tcp.pack_req({:rhr, 0x50, 20817, 1}, 0)
    <<first::binary-size(5), second::binary>> = request
    :ok = :gen_tcp.send(socket, first)
    Process.sleep(50)
    :ok = :gen_tcp.send(socket, second)

    {:ok, resp} = :gen_tcp.recv(socket, Tcp.res_len({:rhr, 0x50, 20817, 1}), 1000)
    assert Tcp.parse_res({:rhr, 0x50, 20817, 1}, resp, 0) == [7]

    :gen_tcp.close(socket)
  end

  test "DB updates from Elixir" do
    model = %{0x50 => %{{:c, 0x5152} => 0}}
    {:ok, s_pid} = Server.start_link(model: model, port: 2002, active: true)
    assert Server.update(s_pid, {:fc, 0x50, 0x5152, 1}) == nil
    assert Server.get_db(s_pid) == %{80 => %{{:c, 20818} => 1}}
    refute_received {:modbus_tcp, {:server_request, {:rc, 80, 20818, 1}}}
  end

  test "with exceptions: true the server answers an unknown address with an exception" do
    model = %{0x50 => %{{:hr, 20817} => 7}}
    {:ok, spid} = Server.start_link(model: model, port: 2020, exceptions: true)
    wait_for_listener(spid)

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, 2020, [:binary, packet: :raw, active: false])
    :ok = :gen_tcp.send(socket, Tcp.pack_req({:rhr, 0x50, 1, 1}, 3))
    assert {:ok, <<3::16, 0::16, 3::16, 0x50, 0x83, 2>>} == :gen_tcp.recv(socket, 9, 1000)
    :gen_tcp.close(socket)

    {:ok, cpid} = Client.start_link(ip: {127, 0, 0, 1}, tcp_port: 2020)
    assert :ok == Client.connect(cpid)
    assert :ok == Client.request(cpid, {:phr, 0x50, 1, 5})
    assert {:error, :eaddr} == Client.confirmation(cpid)
    assert :ok == Client.request(cpid, {:rhr, 0x50, 20817, 1})
    assert {:ok, [7]} == Client.confirmation(cpid)
  end

  test "by default the server does not answer an unknown address" do
    model = %{0x50 => %{{:hr, 20817} => 7}}
    {:ok, spid} = Server.start_link(model: model, port: 2021)
    wait_for_listener(spid)

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, 2021, [:binary, packet: :raw, active: false])
    :ok = :gen_tcp.send(socket, Tcp.pack_req({:rhr, 0x50, 1, 1}, 3))
    assert {:error, :timeout} == :gen_tcp.recv(socket, 0, 300)

    :ok = :gen_tcp.send(socket, Tcp.pack_req({:rhr, 0x50, 20817, 1}, 4))
    {:ok, resp} = :gen_tcp.recv(socket, Tcp.res_len({:rhr, 0x50, 20817, 1}), 1000)
    assert Tcp.parse_res({:rhr, 0x50, 20817, 1}, resp, 4) == [7]
    :gen_tcp.close(socket)
  end

  # The server opens its listener in handle_continue, which runs before any call is handled.
  defp wait_for_listener(spid), do: Server.get_db(spid)
end
