# Changelog

## Unreleased

* CI: Copilot reviews pull requests in full again: they run on GitHub's runners.
* Refreshed `earmark_parser` (1.4.48 → 1.4.49, only for the docs) and removed `earmark`, which
  nothing used, from `mix.lock`.

## 1.0.0

The Modbus TCP Client is now safe to use against real devices. Every existing public function keeps
its name, arity and successful results (`request/3` and `confirmation/2` are added next to them),
and every error is still an atom in an `{:error, reason}` tuple. The major version only marks the behaviour changes listed below, so
projects that depend on `~> 0.3` keep 0.3.x until they choose to upgrade.

* Modbus TCP Client (passive mode): each answer is framed by its MBAP header, so an exception
  answer, which is shorter than a normal one, is read at once instead of waiting for the timeout.
  The whole answer must arrive within the client `timeout`, measured as a single deadline.
* Modbus TCP Client: a Modbus exception answer is returned as `{:error, reason}` with the reasons
  of the exception codes (`:efun`, `:eaddr`, `:einval`, `:edevice`, `:ack`, `:sbusy`, `:nack`,
  `:ememp`, `:error`, `:egpath`, `:egtarg`), or `{:error, :exception}` for an unknown code. In
  active mode an unknown code used to be delivered as `{:error, slave, "Unknown error"}`.
* Modbus TCP Client: an answer is validated against its request before it is decoded and never
  crashes the client. It is `{:error, :bad_frame}` when the unit or the function code do not match
  the request, when the byte count of a read is not the one the requested count needs, or when the
  echo of a write does not match the address and value (FC 5 / 6) or the address and count
  (FC 15 / 16). In active mode it is delivered as `{:modbus_tcp, cmd, {:error, :bad_frame}}`.
* Modbus TCP Client (passive mode): bytes received but not consumed are kept, so an answer cut by a
  timeout is completed by the next `confirmation`. An answer with another transaction id, a late
  answer to an earlier request, is discarded. A header length outside 2..254 means the stream is
  out of step: `{:error, :bad_frame}` and the socket is closed. A protocol id other than 0 is still
  logged and accepted, as in 0.3.13, in passive and in active mode.
* Modbus TCP Client: each passive request gets its own transaction id when it is sent.
* Modbus TCP Client: `request/3` and `confirmation/2` take the `GenServer.call/3` timeout, for a
  client `timeout` longer than 5 seconds. `request/2` and `confirmation/1` keep the 5 s default.
* Modbus TCP Client: `confirmation` without a request waiting for its answer returns
  `{:error, :no_request}` instead of crashing.
* Modbus TCP Client: the debug logs no longer dump the whole client state; failures are logged as
  short warnings.
* Modbus TCP Server: new option `exceptions: true` (default `false`) answers a request the model
  cannot serve (unknown address) with a Modbus exception, illegal data address (code 2). With the
  default the server does not answer such a request, as before.
* Modbus TCP Server: an answer that cannot be sent because the client is gone is logged as a
  warning instead of crashing the connection handler.

### Behaviour changes

These are fixes, but code written against 0.3.x will see them:

* A Modbus exception answer is `{:error, reason}` (for example `{:error, :eaddr}`) instead of
  `{:error, :timeout}`.
* The socket is no longer closed after a timeout or an exception answer. It is still closed after
  a socket error or a stream out of step. In 0.3.x a timeout closed the socket and the next
  request reconnected, which also recovered from a half-open connection (a device that restarts
  without closing the TCP connection). On 1.0.0 the caller must close and reconnect after repeated
  timeouts, or the client waits until the operating system detects the dead connection.
* A malformed answer is `{:error, :bad_frame}` instead of crashing the client process.

## 0.3.14

* Modbus TCP Client (active mode): handles multiple responses received in a single tcp packet.
* Modbus TCP Server: handles multiple requests received in a single tcp packet.
* Modbus TCP Client & Server: reassemble requests/responses split across tcp packets.
* Modbus TCP Client: pending requests are discarded when the connection is closed.

## 0.3.13

* Modbus TCP: the protocol identifier other than Modbus (0x00, 0x00) has been relaxed and logged.

## 0.3.12

* Improve bitstring logging.

## 0.3.11

* Elixir 1.15 (OTP 26) warnings fixed.
* Dependencies updated.
