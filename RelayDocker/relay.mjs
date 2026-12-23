// BeamDesk Zero-Knowledge E2EE Relay & UDP Hole-Punching Server (Linux / Docker / VPS)
// Protocol-identical to Sources/BeamRelay/main.swift — zero external npm dependencies!

import net from "node:net";
import dgram from "node:dgram";

const PORT = Number(process.env.BEAM_RELAY_PORT || process.argv[2] || 47921);
const MAGIC0 = 0x42;
const MAGIC1 = 0x4d;
const VERSION = 1;
const TYPE_RELAY_CONTROL = 0x20;
const TYPE_RELAY_UDP_BIND = 0x21;
const TYPE_RELAY_FORWARD_UDP = 0x22;

/** @type {Map<string, { hostTCP?: net.Socket, clientTCP?: net.Socket, hostUDP?: { address: string, port: number }, clientUDP?: { address: string, port: number } }>} */
const rooms = new Map();

function getRoom(code) {
  let room = rooms.get(code);
  if (!room) {
    room = {};
    rooms.set(code, room);
  }
  return room;
}

function encodeOuter(type, payload) {
  const buf = Buffer.allocUnsafe(4 + payload.length);
  buf[0] = MAGIC0;
  buf[1] = MAGIC1;
  buf[2] = VERSION;
  buf[3] = type;
  payload.copy(buf, 4);
  return buf;
}

function encodeTCPFramed(type, payload) {
  const outer = encodeOuter(type, payload);
  const framed = Buffer.allocUnsafe(4 + outer.length);
  framed.writeUInt32BE(outer.length, 0);
  outer.copy(framed, 4);
  return framed;
}

function decodeOuter(buf) {
  if (buf.length < 4 || buf[0] !== MAGIC0 || buf[1] !== MAGIC1 || buf[2] !== VERSION) return null;
  return { type: buf[3], payload: buf.subarray(4) };
}

function sendRelayControl(socket, obj) {
  if (!socket || socket.destroyed) return;
  const json = Buffer.from(JSON.stringify(obj), "utf8");
  socket.write(encodeTCPFramed(TYPE_RELAY_CONTROL, json));
}

// UDP Server (STUN-like endpoint discovery + zero-knowledge E2EE UDP forwarding)
const udp = dgram.createSocket("udp4");
udp.on("message", (msg, rinfo) => {
  const pkt = decodeOuter(msg);
  if (!pkt) return;

  if (pkt.type === TYPE_RELAY_UDP_BIND && pkt.payload.length >= 3) {
    const codeLen = pkt.payload[0];
    if (pkt.payload.length < 2 + codeLen) return;
    const roomCode = pkt.payload.subarray(1, 1 + codeLen).toString("utf8");
    const role = pkt.payload[1 + codeLen] === 1 ? "host" : "client";
    const room = getRoom(roomCode);

    if (role === "host") {
      room.hostUDP = { address: rinfo.address, port: rinfo.port };
      if (room.clientTCP) sendRelayControl(room.clientTCP, { peerEndpoint: { host: rinfo.address, udpPort: rinfo.port } });
      if (room.hostTCP && room.clientUDP) sendRelayControl(room.hostTCP, { peerEndpoint: { host: room.clientUDP.address, udpPort: room.clientUDP.port } });
    } else {
      room.clientUDP = { address: rinfo.address, port: rinfo.port };
      if (room.hostTCP) sendRelayControl(room.hostTCP, { peerEndpoint: { host: rinfo.address, udpPort: rinfo.port } });
      if (room.clientTCP && room.hostUDP) sendRelayControl(room.clientTCP, { peerEndpoint: { host: room.hostUDP.address, udpPort: room.hostUDP.port } });
    }
  } else if (pkt.type === TYPE_RELAY_FORWARD_UDP && pkt.payload.length >= 3) {
    const codeLen = pkt.payload[0];
    if (pkt.payload.length <= 2 + codeLen) return;
    const roomCode = pkt.payload.subarray(1, 1 + codeLen).toString("utf8");
    const isHost = pkt.payload[1 + codeLen] === 1;
    const inner = pkt.payload.subarray(2 + codeLen);
    const room = rooms.get(roomCode);
    if (!room) return;
    const target = isHost ? room.clientUDP : room.hostUDP;
    if (!target) return;
    const out = encodeOuter(TYPE_RELAY_FORWARD_UDP, inner);
    udp.send(out, target.port, target.address);
  }
});
udp.bind(PORT);

// TCP Server (Room rendezvous + zero-knowledge E2EE control / fallback forwarding)
const tcp = net.createServer((socket) => {
  socket.setNoDelay(true);
  let rxBuf = Buffer.alloc(0);
  let roomCode = null;
  let role = null;

  socket.on("data", (chunk) => {
    rxBuf = Buffer.concat([rxBuf, chunk]);
    while (rxBuf.length >= 4) {
      const len = rxBuf.readUInt32BE(0);
      if (len <= 0 || len > 4 * 1024 * 1024) {
        rxBuf = Buffer.alloc(0);
        break;
      }
      if (rxBuf.length < 4 + len) break;
      const frame = rxBuf.subarray(4, 4 + len);
      rxBuf = rxBuf.subarray(4 + len);
      const pkt = decodeOuter(frame);
      if (!pkt) continue;

      if (pkt.type === TYPE_RELAY_CONTROL) {
        try {
          const msg = JSON.parse(pkt.payload.toString("utf8"));
          if (msg.register) {
            role = msg.register.role;
            roomCode = msg.register.roomCode;
            const deviceName = msg.register.deviceName || "Unknown";
            const room = getRoom(roomCode);
            let other = null;
            if (role === "host") {
              room.hostTCP = socket;
              other = room.clientTCP;
            } else {
              room.clientTCP = socket;
              other = room.hostTCP;
            }
            console.log(`[${new Date().toISOString()}] [${roomCode}] ${role.toUpperCase()} joined: ${deviceName}`);
            sendRelayControl(socket, { registered: { roomCode, peerOnline: Boolean(other) } });
            if (other) {
              sendRelayControl(other, { peerJoined: { role, deviceName } });
              if (role === "host" && room.clientUDP) {
                sendRelayControl(socket, { peerEndpoint: { host: room.clientUDP.address, udpPort: room.clientUDP.port } });
              } else if (role === "client" && room.hostUDP) {
                sendRelayControl(socket, { peerEndpoint: { host: room.hostUDP.address, udpPort: room.hostUDP.port } });
              }
            }
          }
        } catch {
          // ignore malformed control
        }
      } else if (roomCode && role) {
        const room = rooms.get(roomCode);
        const peer = role === "host" ? room?.clientTCP : room?.hostTCP;
        if (peer && !peer.destroyed) {
          peer.write(encodeTCPFramed(pkt.type, pkt.payload));
        }
      }
    }
  });

  const cleanup = () => {
    if (!roomCode || !role) return;
    const room = rooms.get(roomCode);
    if (!room) return;
    let remaining = null;
    if (role === "host" && room.hostTCP === socket) {
      room.hostTCP = undefined;
      room.hostUDP = undefined;
      remaining = room.clientTCP;
    } else if (role === "client" && room.clientTCP === socket) {
      room.clientTCP = undefined;
      room.clientUDP = undefined;
      remaining = room.hostTCP;
    }
    if (!room.hostTCP && !room.clientTCP) {
      rooms.delete(roomCode);
    }
    if (remaining) {
      sendRelayControl(remaining, { peerDisconnected: {} });
    }
  };

  socket.on("close", cleanup);
  socket.on("error", cleanup);
});

tcp.listen(PORT, () => {
  console.log(`[${new Date().toISOString()}] BeamRelay Zero-Knowledge Server listening on TCP/UDP :${PORT}`);
});
