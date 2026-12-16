/// Star Trek: a minimal TCP echo client.
///
/// The whole stack is layered like this:
///
///     Gate  -->  Porter  -->  Connection  -->  Channel  -->  socket
///                 |
///                Dock
///
/// - [Gate]       is the front door of the process: it owns one porter per
///                peer, and hands the ships to the right one;
/// - [Porter]     is the worker for one peer: it packs the ships into
///                fragments, keeps the [Dock] (the queue of unfinished ships)
///                and tracks which departures already got their response;
/// - [Connection] carries the state machine of the link: 'preparing', 'ready',
///                'expired', 'error';
/// - [Channel]    is one socket plus a reader/writer pair for the bytes.
///
/// This example wires all of them together for TCP, and shows the whole life
/// cycle: open a channel, drive the state machine until 'ready', dock a
/// porter, send a package through the gate, receive the echo back as an
/// arrival, then close everything.
///
/// The source is split in two files:
///
/// - this file: [main] first, then the shells of the application - the ships,
///   the porter, the gate and their delegates - and finally the TCP
///   scaffolding (hub, channel, socket), which is demonstration code only: a
///   real project would reuse its own hub instead;
/// - 'gate.dart': the reusable gate, which holds its hub and drives both
///   layers in one loop ([BaseGate], [AutoGate]); most applications copy it
///   as it is.
///
/// Run it with:
///
///     dart run example/example.dart
///
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:object_key/object_key.dart';

import 'package:startrek/nio.dart';
import 'package:startrek/startrek.dart';

// [AutoGate] is the ready-made gate: it holds its hub, and drives both layers
// in one loop, so the demo only has to fill in the app-specific shells
import 'gate.dart';

/// The heartbeat knobs, shared by every connection of this process:
/// an idle link heartbeats (PING) after [TimedConnection.EXPIRES] of silence,
/// and is considered dead after [TimedConnection.DEADLINE] without any
/// inbound data - which must cover more than one heartbeat round, or a single
/// lost 'PONG' would tear a healthy link down.
const Duration heartbeatInterval = Duration(seconds: 10);
const Duration heartbeatDeadline = Duration(seconds: 32);

Future<void> main() async {
  // 0. a tiny echo server, so the example runs without any remote peer
  io.ServerSocket server = await io.ServerSocket.bind(io.InternetAddress.loopbackIPv4, 0);
  server.listen((io.Socket sock) {
    // echo every chunk back to the sender
    sock.listen((Uint8List data) {
      try {
        sock.add(data);
      } catch (e) {
        // the client is gone, drop this session
        print('echo server: $e');
        sock.destroy();
      }
    }, onError: (Object e) {
      // the client reset the connection, nothing to do
      sock.destroy();
    }, onDone: () {
      sock.destroy();
    });
  });
  InetSocketAddress remote = InetSocketAddress('127.0.0.1', server.port);
  print('echo server listening on $remote');

  // 1. tune the heartbeat knobs before any connection is created
  TimedConnection.EXPIRES = heartbeatInterval;
  TimedConnection.DEADLINE = heartbeatDeadline;
  print('heartbeat: every $heartbeatInterval, dead after $heartbeatDeadline');

  // 2. the hub owns the channels and connections, the gate owns the hub and
  //    docks one porter per peer; both only hold weak references to their
  //    delegates, so the caller owns the strong ones
  EchoHub hub = EchoHub();
  EchoPorterDelegate delegate = EchoPorterDelegate();
  EchoGate gate = EchoGate(delegate)..hub = hub;

  // 3. connect through the gate: it hooks the events of the new connection,
  //    and hands the data it receives to the porter of that peer
  Connection? conn = await gate.connect(remote: remote);
  if (conn == null) {
    print('failed to connect to $remote');
    await server.close();
    return;
  }

  // 4. start the gate: its loop drives the hub (receive, tick) and the
  //    porters (send ships) every 128ms, until [AutoGate.stop] is called
  await gate.start();

  // 5. the gate docks a porter as soon as the connection gets 'ready';
  //    the package is handed to the gate, not to the connection
  await gate.waitDocked(timeout: const Duration(seconds: 5));
  Uint8List outgo = Uint8List.fromList(utf8.encode('hello, interstellar transport!'));
  bool queued = await gate.sendData(outgo, remote: remote);
  print('queued ${outgo.length} byte(s): ${utf8.decode(outgo)}, $queued');

  // 6. the echo comes back asynchronously, and is assembled into an arrival
  //    by the porter before reaching the delegate
  EchoArrival? income = await delegate.waitReceived(timeout: const Duration(seconds: 5));
  if (income == null) {
    print('no response');
  } else {
    print('arrived ${income.data.length} byte(s): ${utf8.decode(income.data)}');
  }

  // 7. cleanup: stop the loop first, then close the porters (closing a porter
  //    closes the connection under it)
  print('closing...');
  await gate.stop();
  await gate.shutdown();
  await server.close();
}

//
//  Ships
//

/// A disposable outgo ship: it carries the whole payload in one fragment, and
/// does not wait for any response, because the echo server acknowledges
/// nothing. A reliable ship would set [isImportant] and answer
/// [checkResponse] for the SN of the arrival.
class EchoDeparture extends DepartureShip {
  EchoDeparture(this.payload) {
    // the porter drains this list in place while sending
    _fragments.add(payload);
  }

  final Uint8List payload;
  final List<Uint8List> _fragments = [];

  static int _sequence = 0;
  final int _sn = ++_sequence;

  @override
  int get sn => _sn;

  @override
  List<Uint8List> get fragments => _fragments;

  @override
  bool get isImportant => false;

  @override
  bool checkResponse(Arrival response) => false;

}

/// An income ship: one received chunk is one whole package, so no fragment
/// assembling is needed and [assemble] just returns itself.
class EchoArrival extends ArrivalShip {
  EchoArrival(this.data, [DateTime? now]) : super(now);

  final Uint8List data;

  static int _sequence = 0;
  final int _sn = ++_sequence;

  @override
  int get sn => _sn;

  @override
  Arrival? assemble(Arrival ship) => this;

}

//
//  Porter
//

/// The worker of one peer: it turns the received bytes into arrivals, and the
/// payload into departures; both halves are already implemented by
/// [StarPorter], only the packing is left to the subclass.
class EchoPorter extends StarPorter {
  EchoPorter({required super.remote, super.local});

  @override
  Future<bool> sendData(Uint8List payload) async => await sendShip(EchoDeparture(payload));

  @override
  List<Arrival> getArrivals(Uint8List data) => [EchoArrival(data)];

  @override
  Future<Arrival?> checkArrival(Arrival income) async => income;

  @override
  Future<void> heartbeat() async {
    // the echo server answers nothing: a real peer replies 'PONG' here to the
    // 4-byte 'PING', which is what tells the connection the link is alive
  }

}

//
//  Gate
//

/// The front door: it owns the hub, creates one [EchoPorter] per peer, and
/// docks them to their connections. The loop, the porter pool and the status
/// bookkeeping are all inherited from [AutoGate] / [StarGate].
class EchoGate extends AutoGate<EchoHub> {
  EchoGate(this.porterDelegate) {
    delegate = porterDelegate;
  }

  /// the porter calls back here with the arrivals and the sent ships
  final PorterDelegate porterDelegate;

  final Completer<void> _docked = Completer<void>();

  /// Connect to the peer, and let the gate handle the events of the link.
  Future<Connection?> connect({required SocketAddress remote, SocketAddress? local}) async {
    EchoHub? hub = this.hub;
    if (hub == null) {
      assert(false, 'hub not attached');
      return null;
    }
    // channel level errors (a socket that failed) are reported to the gate
    hub.delegate = this;
    Connection? conn = await hub.connect(remote: remote, local: local);
    if (conn is BaseConnection) {
      // the 'delegate' hook is defined by BaseConnection, not by the interface
      conn.delegate = this;
    }
    return conn;
  }

  /// Completes when the first porter is docked, i.e. the link is usable.
  Future<void> waitDocked({Duration timeout = const Duration(seconds: 5)}) async {
    if (_docked.isCompleted) {
      return;
    }
    try {
      await _docked.future.timeout(timeout);
    } on TimeoutException {
      print('porter not docked in time');
    }
  }

  /// Close every porter and purge them from the pool: the caller decides
  /// when the process stops working.
  Future<void> shutdown() async {
    for (Porter worker in allPorters().toList()) {
      await worker.close();
    }
    await process();
  }

  @override
  Porter createPorter({required SocketAddress remote, SocketAddress? local}) =>
      EchoPorter(remote: remote, local: local)..delegate = porterDelegate;

  @override
  Future<void> onConnectionStateChanged(ConnectionState? previous, ConnectionState? current, Connection connection) async {
    print('  [link] ${previous?.name ?? 'null'} -> ${current?.name ?? 'null'}');
    // the superclass docks (or undocks) the porter for this status change
    await super.onConnectionStateChanged(previous, current, connection);
    if (current?.index == ConnectionStateOrder.ready.index && !_docked.isCompleted) {
      _docked.complete();
    }
  }

}

//
//  Delegates
//

/// Receives the events of the porters: the arrivals, the ships sent, and the
/// errors. The connection events go to the gate, which forwards the data to
/// the porter of that connection.
class EchoPorterDelegate implements PorterDelegate {
  final Completer<EchoArrival> _received = Completer<EchoArrival>();

  Future<EchoArrival?> waitReceived({Duration timeout = const Duration(seconds: 5)}) async {
    try {
      return await _received.future.timeout(timeout);
    } on TimeoutException {
      return null;
    }
  }

  @override
  Future<void> onPorterReceived(Arrival arrival, Porter porter) async {
    if (arrival is EchoArrival) {
      print('  [dock] recv ${arrival.data.length} byte(s)');
      if (!_received.isCompleted) {
        _received.complete(arrival);
      }
    } else {
      print('  [dock] recv unknown ship: $arrival');
    }
  }

  @override
  Future<void> onPorterSent(Departure departure, Porter porter) async {
    if (departure is EchoDeparture) {
      print('  [dock] sent ${departure.payload.length} byte(s)');
    }
  }

  @override
  Future<void> onPorterFailed(IOError error, Departure departure, Porter porter) async {
    print('  [dock] fail: $error');
  }

  @override
  Future<void> onPorterError(IOError error, Departure departure, Porter porter) async {
    print('  [dock] error: $error');
  }

  @override
  Future<void> onPorterStatusChanged(PorterStatus previous, PorterStatus current, Porter porter) async {
    print('  [dock] status: ${previous.name} -> ${current.name}');
  }

}

//
//  Socket  (demonstration only: a real project brings its own hub, channel
//           and socket, this part is here just to make the demo runnable)
//

/// A [SocketChannel] backed by a dart:io [io.Socket].
///
/// The incoming stream is buffered here, so that [read] can serve any
/// requested length without blocking: [BaseHub] polls every tick, and a
/// blocking read would stall the whole hub.
class EchoSocketChannel extends AbstractSelectableChannel implements SocketChannel {
  EchoSocketChannel(this._sock) {
    _sock.listen(_onData, onError: _onError, onDone: _onDone);
  }

  final io.Socket _sock;

  final List<Uint8List> _chunks = [];
  int _length = 0;

  void _onData(Uint8List data) {
    if (data.isEmpty) {
      return;
    }
    _chunks.add(data);
    _length += data.length;
  }

  void _onError(Object error, StackTrace stackTrace) {
    print('socket error: $error');
    close();
  }

  void _onDone() {
    // the peer closed the connection (or the socket failed): mark it closed
    close();
  }

  @override
  Future<void> implCloseChannel() async => _sock.destroy();

  @override
  void implConfigureBlocking(bool block) {
    // dart:io sockets are always non-blocking, nothing to do
  }

  @override
  bool get isBound => !isClosed;

  @override
  bool get isConnected => !isClosed;

  @override
  SocketAddress? get localAddress =>
      InetSocketAddress(_sock.address.address, _sock.port);

  @override
  SocketAddress? get remoteAddress =>
      InetSocketAddress(_sock.remoteAddress.address, _sock.remotePort);

  @override
  Future<SocketChannel?> bind(SocketAddress local) async {
    // already connected, nothing to bind
    return null;
  }

  @override
  Future<bool> connect(SocketAddress remote) async {
    // connected when created
    return !isClosed;
  }

  @override
  Future<Uint8List?> read(int maxLen) async {
    if (_length == 0) {
      // nothing arrived yet: let the hub try again on the next tick
      return null;
    }
    BytesBuilder builder = BytesBuilder(copy: false);
    int count = 0;
    while (count < maxLen && _chunks.isNotEmpty) {
      Uint8List chunk = _chunks.first;
      int need = maxLen - count;
      if (chunk.length <= need) {
        builder.add(chunk);
        count += chunk.length;
        _chunks.removeAt(0);
      } else {
        builder.add(chunk.sublist(0, need));
        _chunks[0] = chunk.sublist(need);
        count = maxLen;
      }
    }
    _length -= count;
    return builder.takeBytes();
  }

  @override
  Future<int> write(Uint8List src) async {
    if (isClosed) {
      return -1;
    }
    _sock.add(src);
    // queued only: the kernel may still fail on the real transmission
    return src.length;
  }

}

//
//  Channel
//

/// A TCP channel: one [EchoSocketChannel] plus the reader/writer pair that
/// [BaseChannel] uses to move bytes in and out.
class EchoChannel extends BaseChannel<SocketChannel> {
  EchoChannel({super.remote, super.local});

  @override
  SocketReader createReader() => EchoChannelReader(this);

  @override
  SocketWriter createWriter() => EchoChannelWriter(this);

}

class EchoChannelReader extends ChannelController<SocketChannel> implements SocketReader {
  EchoChannelReader(super.channel);

  @override
  Future<Uint8List?> read(int maxLen) async {
    SocketChannel? sock = socket;
    if (sock == null || sock.isClosed) {
      throw ClosedChannelException();
    }
    return await sock.read(maxLen);
  }

  @override
  Future<Pair<Uint8List?, SocketAddress?>> receive(int maxLen) async {
    Uint8List? data = await read(maxLen);
    return Pair<Uint8List?, SocketAddress?>(data, data == null ? null : remoteAddress);
  }

}

class EchoChannelWriter extends ChannelController<SocketChannel> implements SocketWriter {
  EchoChannelWriter(super.channel);

  @override
  Future<int> write(Uint8List src) async {
    SocketChannel? sock = socket;
    if (sock == null || sock.isClosed) {
      throw ClosedChannelException();
    }
    return await sock.write(src);
  }

  @override
  Future<int> send(Uint8List src, SocketAddress target) async {
    // a TCP channel is always connected, so the target must be the remote
    if (target != remoteAddress) {
      throw ArgumentError('target error: $target, remote=$remoteAddress');
    }
    return await write(src);
  }

}

//
//  Hub
//

/// This hub keeps the channels in a dictionary and creates a plain
/// [BaseConnection] for every remote address; a UDP hub would create
/// connections per (remote, local) pair instead.
class EchoHub extends BaseHub {
  final Map<String, Channel> _channels = {};

  String _key(SocketAddress remote, SocketAddress? local) {
    if (local == null) {
      return '$remote';
    }
    return '$remote <-> $local';
  }

  @override
  Iterable<Channel> get allChannels => _channels.values.toList();  // copy: the hub removes channels while iterating

  @override
  Channel? removeChannel(Channel? channel, {SocketAddress? remote, SocketAddress? local}) {
    if (channel == null) {
      return null;
    }
    for (MapEntry<String, Channel> entry in _channels.entries.toList()) {
      if (identical(entry.value, channel)) {
        _channels.remove(entry.key);
        return entry.value;
      }
    }
    return null;
  }

  @override
  Connection createConnection({required SocketAddress remote, SocketAddress? local}) =>
      BaseConnection(remote: remote, local: local);

  @override
  Future<Channel?> open({SocketAddress? remote, SocketAddress? local}) async {
    if (remote is! InetSocketAddress) {
      print('remote address error: $remote');
      return null;
    }
    String key = _key(remote, local);
    Channel? cached = _channels[key];
    if (cached != null) {
      return cached;
    }
    io.Socket sock;
    try {
      sock = await io.Socket.connect(remote.host, remote.port);
    } on io.SocketException catch (e) {
      print('failed to open channel: $remote, $e');
      return null;
    }
    SocketAddress pair = InetSocketAddress(sock.remoteAddress.address, sock.remotePort);
    SocketAddress host = InetSocketAddress(sock.address.address, sock.port);
    EchoChannel channel = EchoChannel(remote: pair, local: host);
    await channel.setSocket(EchoSocketChannel(sock));
    _channels[key] = channel;
    return channel;
  }

}
