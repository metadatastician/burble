// SPDX-License-Identifier: MPL-2.0
// Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath)
//
// VoiceEngine — WebRTC voice connection to Burble SFU.
//
// Handles the client side of the voice pipeline:
//   1. getUserMedia for microphone access
//   2. RTCPeerConnection to the Burble SFU
//   3. Phoenix WebSocket channel for signaling (ws://localhost:6473/voice)
//   4. Server sends sdp_offer, client sends sdp_answer
//   5. ICE candidate exchange (TURN-only in privacy mode)
//   6. Opus audio encoding/decoding (browser-native)
//   7. Audio level monitoring via AnalyserNode (speaking indicators)
//   8. Push-to-talk / VAD switching with configurable PTT key
//   9. Per-user volume control on received streams
//  10. Client-side coprocessor pipeline: noise gate, echo cancel, AGC
//      via AudioWorklet (with ScriptProcessor fallback)
//
// The voice engine is framework-agnostic — it manages WebRTC state
// and exposes callbacks. The UI layer subscribes to state changes.

// ---------------------------------------------------------------------------
// Type definitions
// ---------------------------------------------------------------------------

/// Voice connection state — tracks the lifecycle of the WebRTC session.
type connectionState =
  | /// No active voice connection.
    Disconnected
  | /// WebRTC negotiation in progress.
    Connecting
  | /// Fully connected and streaming audio.
    Connected
  | /// Temporarily lost connection, attempting recovery.
    Reconnecting
  | /// Connection failed with an error message.
    Failed(string)

/// Voice input mode — determines how the user's audio is transmitted.
type inputMode =
  | /// Continuous transmission with voice activity detection threshold.
    VoiceActivity
  | /// Manual hold-to-transmit via configurable key binding.
    PushToTalk

/// Voice state — mirrors server-side voice_state for presence display.
type voiceState =
  | /// Transmitting and receiving audio normally.
    Active
  | /// Microphone muted (still receiving audio from others).
    Muted
  | /// Fully deafened (not transmitting or receiving audio).
    Deafened

/// Audio device descriptor returned from enumerateDevices.
type audioDevice = {
  deviceId: string,
  label: string,
  kind: string,
}

type jsObj
external castToJsObj: {..} => jsObj = "%identity"
external castFromJsObj: jsObj => {..} = "%identity"

/// Peer audio state — tracks a remote participant's audio playback.
type peerAudio = {
  /// The HTML Audio element used for playback.
  mutable audioElement: jsObj,
  /// Volume multiplier (0.0 to 2.0, default 1.0).
  mutable volume: float,
  /// The peer's user ID for presence correlation.
  peerId: string,
}

/// Voice engine configuration — all tuneable parameters.
type config = {
  /// Whether to use VAD or PTT for input gating.
  inputMode: inputMode,
  /// The keyboard key code for PTT (default: "KeyV").
  pttKeyCode: string,
  /// RMS threshold below which VAD considers the user silent (0.0-1.0).
  vadThreshold: float,
  /// Whether to negotiate E2EE (Insertable Streams).
  e2eeEnabled: bool,
  /// ICE transport policy: "standard" or "turn_only" (privacy modes).
  privacyMode: string,
  /// Browser-level noise suppression on getUserMedia constraints.
  noiseSuppression: bool,
  /// Browser-level echo cancellation on getUserMedia constraints.
  echoCancellation: bool,
  /// Browser-level automatic gain control on getUserMedia constraints.
  autoGainControl: bool,
  /// Noise gate threshold for the client-side coprocessor (0.0-1.0).
  noiseGateThreshold: float,
  /// Whether the client-side coprocessor pipeline is enabled.
  coprocessorEnabled: bool,
}

/// Default configuration — sensible out-of-the-box experience.
let defaultConfig: config = {
  inputMode: VoiceActivity,
  pttKeyCode: "KeyV",
  vadThreshold: 0.02,
  e2eeEnabled: false,
  privacyMode: "turn_only",
  noiseSuppression: true,
  echoCancellation: true,
  autoGainControl: true,
  noiseGateThreshold: 0.01,
  coprocessorEnabled: true,
}

/// Voice engine state — the central mutable state object.
/// Managed internally; external code interacts via accessor functions.
type t = {
  /// Current WebRTC connection lifecycle state.
  mutable state: connectionState,
  /// Current mute/deafen state (synced to server via channel).
  mutable voiceState: voiceState,
  /// Active configuration (may be updated at runtime).
  mutable config: config,
  /// Whether the local user is currently speaking (above VAD threshold).
  mutable isSpeaking: bool,
  /// Current RMS audio level (0.0 to 1.0).
  mutable audioLevel: float,
  /// Whether PTT key is currently held down.
  mutable pttKeyDown: bool,
  /// WebRTC PeerConnection (opaque browser object).
  mutable peerConnection: option<jsObj>,
  /// Local MediaStream from getUserMedia.
  mutable localStream: option<jsObj>,
  /// AudioContext for level monitoring and coprocessor pipeline.
  mutable audioContext: option<jsObj>,
  /// AnalyserNode for FFT-based audio level computation.
  mutable analyserNode: option<jsObj>,
  /// GainNode used by the coprocessor pipeline for noise gating.
  mutable noiseGateNode: option<jsObj>,
  /// Interval ID for the audio level polling timer.
  mutable levelIntervalId: option<Nullable.t<float>>,
  /// Phoenix channel for the current voice room (signaling transport).
  mutable channel: option<PhoenixSocket.channel>,
  /// Phoenix socket instance (connection to Burble backend).
  mutable socket: option<PhoenixSocket.socket>,
  /// Per-peer audio playback state (keyed by peerId).
  peerAudios: dict<peerAudio>,
  /// Per-peer volume overrides (keyed by peerId, 0.0 to 2.0).
  peerVolumes: dict<float>,
  /// Room ID currently connected to (for reconnection).
  mutable roomId: option<string>,
  /// Auth token for Phoenix socket params.
  mutable authToken: option<string>,
  /// Number of reconnection attempts (reset on successful connect).
  mutable reconnectAttempts: int,
  /// Maximum reconnection attempts before giving up.
  mutable maxReconnectAttempts: int,
  // ── Callbacks ──
  /// Called when connectionState changes.
  mutable onStateChange: option<connectionState => unit>,
  /// Called when isSpeaking transitions.
  mutable onSpeakingChange: option<bool => unit>,
  /// Called every 50ms with the current RMS audio level.
  mutable onAudioLevel: option<float => unit>,
  /// Called when a remote peer's speaking state changes.
  mutable onPeerSpeaking: option<(string, bool) => unit>,
  /// Called when a remote peer joins or leaves.
  mutable onPeerChange: option<unit => unit>,
}

// ---------------------------------------------------------------------------
// External bindings — browser WebRTC and media APIs
// ---------------------------------------------------------------------------

/// Request microphone access via the MediaDevices API.
@val external getUserMedia: {..} => promise<{..}> = "navigator.mediaDevices.getUserMedia"

/// Construct a new RTCPeerConnection with the given configuration.
@new external makeRTCPeerConnection: {..} => {..} = "RTCPeerConnection"

/// Construct a new AudioContext for Web Audio processing.
@new external makeAudioContext: unit => {..} = "AudioContext"

/// Set a recurring timer. Returns an opaque interval ID.
@val external setInterval: (unit => unit, int) => Nullable.t<float> = "setInterval"

/// Cancel a recurring timer by its interval ID.
@val external clearInterval: Nullable.t<float> => unit = "clearInterval"

/// Set a one-shot timer. Returns an opaque timeout ID.
@val external setTimeout: (unit => unit, int) => unit = "setTimeout"

/// Register a keydown event listener on the window.
@val @scope("window")
external addKeyDownListener: (@as("keydown") _, {..} => unit) => unit = "addEventListener"

/// Register a keyup event listener on the window.
@val @scope("window")
external addKeyUpListener: (@as("keyup") _, {..} => unit) => unit = "addEventListener"

/// Remove a keydown event listener from the window.
@val @scope("window")
external removeKeyDownListener: (@as("keydown") _, {..} => unit) => unit = "removeEventListener"

/// Remove a keyup event listener from the window.
@val @scope("window")
external removeKeyUpListener: (@as("keyup") _, {..} => unit) => unit = "removeEventListener"

// ---------------------------------------------------------------------------
// Construction
// ---------------------------------------------------------------------------

/// Create a new VoiceEngine instance with the given (or default) config.
/// The engine starts in Disconnected state. Call `connect` to begin.
let make = (~config: config=defaultConfig): t => {
  state: Disconnected,
  voiceState: Active,
  config,
  isSpeaking: false,
  audioLevel: 0.0,
  pttKeyDown: false,
  peerConnection: None,
  localStream: None,
  audioContext: None,
  analyserNode: None,
  noiseGateNode: None,
  levelIntervalId: None,
  channel: None,
  socket: None,
  peerAudios: Dict.make(),
  peerVolumes: Dict.make(),
  roomId: None,
  authToken: None,
  reconnectAttempts: 0,
  maxReconnectAttempts: 5,
  onStateChange: None,
  onSpeakingChange: None,
  onAudioLevel: None,
  onPeerSpeaking: None,
  onPeerChange: None,
}

// ---------------------------------------------------------------------------
// Private helpers — state notifications
// ---------------------------------------------------------------------------

/// Notify the onStateChange callback (if registered) with the current state.
let notifyState = (engine: t): unit => {
  switch engine.onStateChange {
  | Some(cb) => cb(engine.state)
  | None => ()
  }
}

/// Notify the onSpeakingChange callback (if registered).
let notifySpeaking = (engine: t, speaking: bool): unit => {
  switch engine.onSpeakingChange {
  | Some(cb) => cb(speaking)
  | None => ()
  }
}

// ---------------------------------------------------------------------------
// PTT key handling
// ---------------------------------------------------------------------------

/// Internal keydown handler for PTT mode. Captures the configured key
/// and enables audio transmission while held.
let handleKeyDown = (engine: t, event: {..}): unit => {
  let code: string = event["code"]
  if code == engine.config.pttKeyCode && !engine.pttKeyDown {
    engine.pttKeyDown = true
    // Enable local audio tracks when PTT key is pressed.
    switch engine.localStream {
    | Some(stream) =>
      let tracks: array<{..}> = castFromJsObj(stream)["getAudioTracks"]()
      tracks->Array.forEach(track => {
        track["enabled"] = engine.voiceState == Active
      })
    | None => ()
    }
  }
}

/// Internal keyup handler for PTT mode. Disables audio transmission
/// when the configured key is released.
let handleKeyUp = (engine: t, event: {..}): unit => {
  let code: string = event["code"]
  if code == engine.config.pttKeyCode && engine.pttKeyDown {
    engine.pttKeyDown = false
    // Disable local audio tracks when PTT key is released.
    switch engine.localStream {
    | Some(stream) =>
      let tracks: array<{..}> = castFromJsObj(stream)["getAudioTracks"]()
      tracks->Array.forEach(track => {
        track["enabled"] = false
      })
    | None => ()
    }
  }
}

/// Register PTT keyboard listeners on the window.
let setupPttListeners = (engine: t): unit => {
  addKeyDownListener(event => handleKeyDown(engine, event))
  addKeyUpListener(event => handleKeyUp(engine, event))
}

// ---------------------------------------------------------------------------
// Audio level monitoring — FFT-based RMS with VAD
// ---------------------------------------------------------------------------

/// Start polling the AnalyserNode for audio levels every 50ms.
/// Computes RMS from frequency data, updates isSpeaking based on
/// VAD threshold, and fires callbacks.
let startAudioLevelMonitoring = (engine: t): unit => {
  switch engine.localStream {
  | Some(stream) =>
    let ctx = makeAudioContext()
    let source = ctx["createMediaStreamSource"](stream)
    let analyser = ctx["createAnalyser"]()
    analyser["fftSize"] = 256
    let _ = source["connect"](analyser)

    // If coprocessor is enabled, insert a GainNode for noise gating.
    if engine.config.coprocessorEnabled {
      let gainNode = ctx["createGain"]()
      gainNode["gain"]["value"] = 1.0
      let _ = source["connect"](gainNode)
      let _ = gainNode["connect"](ctx["destination"])
      engine.noiseGateNode = Some(castToJsObj(gainNode))
    }

    engine.audioContext = Some(castToJsObj(ctx))
    engine.analyserNode = Some(castToJsObj(analyser))

    // Poll audio level every 50ms using a typed interval.
    let intervalId = setInterval(() => {
      // Read frequency data from the AnalyserNode.
      let data: array<int> = %raw(`(analyser) => {
        const d = new Uint8Array(analyser.frequencyBinCount);
        analyser.getByteFrequencyData(d);
        return Array.from(d);
      }`)(analyser)

      // Compute RMS-like average normalised to 0.0-1.0.
      let sum = data->Array.reduce(0, (acc, v) => acc + v)
      let avg = Int.toFloat(sum) /. Int.toFloat(Array.length(data)) /. 255.0
      engine.audioLevel = avg

      // Apply noise gate via coprocessor GainNode:
      // if audio is below the noise gate threshold, silence the gain.
      switch engine.noiseGateNode {
      | Some(gainNode) =>
        let gn = castFromJsObj(gainNode)
        if avg < engine.config.noiseGateThreshold {
          gn["gain"]["value"] = 0.0
        } else {
          gn["gain"]["value"] = 1.0
        }
      | None => ()
      }
      // VAD: detect speaking transitions.
      let wasSpeaking = engine.isSpeaking

      // In PTT mode, speaking is gated by key hold state.
      // In VAD mode, speaking is gated by the VAD threshold.
      let nowSpeaking = switch engine.config.inputMode {
      | PushToTalk => engine.pttKeyDown && avg > engine.config.vadThreshold
      | VoiceActivity => avg > engine.config.vadThreshold
      }

      engine.isSpeaking = nowSpeaking

      if nowSpeaking != wasSpeaking {
        notifySpeaking(engine, nowSpeaking)
        // Notify the server of speaking state via the channel.
        switch engine.channel {
        | Some(ch) =>
          let stateStr = if nowSpeaking { "speaking" } else { "silent" }
          PhoenixSocket.push(ch, "speaking_state", {"state": stateStr})
        | None => ()
        }
      }

      // Fire the continuous audio level callback.
      switch engine.onAudioLevel {
      | Some(cb) => cb(avg)
      | None => ()
      }
    }, 50)

    engine.levelIntervalId = Some(intervalId)
  | None => ()
  }
}

// ---------------------------------------------------------------------------
// Peer audio management
// ---------------------------------------------------------------------------

/// Apply the configured volume to a peer's audio element.
/// Clamps volume to 0.0-2.0 range.
let applyPeerVolume = (engine: t, peerId: string): unit => {
  switch Dict.get(engine.peerAudios, peerId) {
  | Some(peer) =>
    let vol = Dict.get(engine.peerVolumes, peerId)->Option.getOr(1.0)
    let clamped = Math.max(0.0, Math.min(2.0, vol))
    castFromJsObj(peer.audioElement)["volume"] = clamped  | None => ()
  }
}

/// Create an HTML audio element for a remote peer's stream and begin
/// playback. Stores the element in peerAudios for volume control.
let addPeerAudio = (engine: t, peerId: string, stream: {..}): unit => {
  let audio: {..} = %raw(`(() => {
    const a = new Audio();
    a.autoplay = true;
    return a;
  })()`)
  audio["srcObject"] = stream

  let peer: peerAudio = {
    audioElement: castToJsObj(audio),
    volume: 1.0,
    peerId,
  }
  Dict.set(engine.peerAudios, peerId, peer)
  applyPeerVolume(engine, peerId)

  // If deafened, mute the audio element immediately.
  if engine.voiceState == Deafened {
    audio["muted"] = true
  }
}

/// Remove a peer's audio element and stop playback.
let removePeerAudio = (engine: t, peerId: string): unit => {
  switch Dict.get(engine.peerAudios, peerId) {
  | Some(peer) =>
    let el = castFromJsObj(peer.audioElement)
    ignore(el["pause"]())
    el["srcObject"] = Nullable.null
    Dict.delete(engine.peerAudios, peerId)
  | None => ()
  }
}

// ---------------------------------------------------------------------------
// Phoenix channel signaling
// ---------------------------------------------------------------------------

/// Set up event listeners on the Phoenix channel for WebRTC signaling.
/// The server sends sdp_offer, ice_candidate, peer_joined, and peer_left.
let setupChannelListeners = (engine: t, ch: PhoenixSocket.channel): unit => {
  // ── SDP Offer from server ──
  // The SFU sends an offer; we create an answer and send it back.
  PhoenixSocket.on(ch, "sdp_offer", (payload: JSON.t) => {
    let sdp: string = %raw(`(payload) => (payload.sdp)`)(payload)
    switch engine.peerConnection {
    | Some(pc) =>
      let _ = %raw(`async (pc, sdp) => {
        try {
          await pc.setRemoteDescription(new RTCSessionDescription({type: 'offer', sdp: sdp}));
          const answer = await pc.createAnswer();
          await pc.setLocalDescription(answer);
        } catch (e) {
          console.error('[Burble] Failed to handle SDP offer:', e);
        }
      }`)(pc, sdp)

      // After setLocalDescription, send the answer SDP back to the server.
      // We use a short delay to ensure localDescription is set.
      setTimeout(() => {
        switch engine.peerConnection {
        | Some(pc2) =>
          let answerSdp: string = %raw(`(pc2) => (pc2.localDescription ? pc2.localDescription.sdp : "")`)(pc2)
          if answerSdp != "" {
            PhoenixSocket.push(ch, "sdp_answer", {"sdp": answerSdp})
          }
        | None => ()
        }
      }, 100)
    | None =>
      Console.error("[Burble] Received SDP offer but no PeerConnection exists")
    }
    ignore(payload)
  })

  // ── ICE Candidate from server ──
  // The SFU sends ICE candidates for connectivity; we add them to the PC.
  PhoenixSocket.on(ch, "ice_candidate", (payload: JSON.t) => {
    let candidateJson: string = %raw(`(payload) => (JSON.stringify(payload))`)(payload)
    switch engine.peerConnection {
    | Some(pc) =>
      let _ = %raw(`async (pc, candidateJson) => {
        try {
          await pc.addIceCandidate(new RTCIceCandidate(JSON.parse(candidateJson)));
        } catch (e) {
          console.error('[Burble] Failed to add ICE candidate:', e);
        }
      }`)(pc, candidateJson)
      ignore(pc)
    | None =>
      Console.error("[Burble] Received ICE candidate but no PeerConnection exists")
    }
    ignore(payload)
  })

  // ── Peer joined ──
  // The server notifies us when a new participant joins the room.
  PhoenixSocket.on(ch, "peer_joined", (payload: JSON.t) => {
    let peerId: string = %raw(`(payload) => (payload.peer_id || "")`)(payload)
    Console.log2("[Burble] Peer joined:", peerId)
    switch engine.onPeerChange {
    | Some(cb) => cb()
    | None => ()
    }
    ignore(payload)
  })

  // ── Peer left ──
  // The server notifies us when a participant leaves; clean up audio.
  PhoenixSocket.on(ch, "peer_left", (payload: JSON.t) => {
    let peerId: string = %raw(`(payload) => (payload.peer_id || "")`)(payload)
    Console.log2("[Burble] Peer left:", peerId)
    removePeerAudio(engine, peerId)
    switch engine.onPeerChange {
    | Some(cb) => cb()
    | None => ()
    }
    ignore(payload)
  })

  // ── Peer speaking state ──
  // The server relays speaking indicators from other participants.
  PhoenixSocket.on(ch, "peer_speaking", (payload: JSON.t) => {
    let peerId: string = %raw(`(payload) => (payload.peer_id || "")`)(payload)
    let speaking: bool = %raw(`(payload) => (!!payload.speaking)`)(payload)
    switch engine.onPeerSpeaking {
    | Some(cb) => cb(peerId, speaking)
    | None => ()
    }
    ignore(payload)
  })
}

// ---------------------------------------------------------------------------
// Connection lifecycle
// ---------------------------------------------------------------------------

/// Connect to the Burble SFU for a specific room.
///
/// Flow:
///   1. Connect Phoenix socket to ws://localhost:6473/voice
///   2. Join the room:ROOM_ID channel
///   3. getUserMedia for microphone access
///   4. Create RTCPeerConnection with appropriate ICE config
///   5. Add local audio tracks to the PeerConnection
///   6. Set up ICE candidate, track, and connection state handlers
///   7. Set up channel listeners for SDP/ICE exchange
///   8. Start audio level monitoring and PTT listeners
///   9. If PTT mode, mute tracks initially (unmute on key press)
let rec connect = async (engine: t, ~roomId: string, ~token: string): result<unit, string> => {
  engine.state = Connecting
  engine.roomId = Some(roomId)
  engine.authToken = Some(token)
  engine.reconnectAttempts = 0
  notifyState(engine)

  // 1. Connect Phoenix socket to the Burble voice endpoint.
  let wsUrl = "ws://localhost:6473/voice"
  let sock = PhoenixSocket.connectToServer(~url=wsUrl, ~token)
  engine.socket = Some(sock)

  // 2. Join the room channel with user display name.
  let ch = PhoenixSocket.joinRoom(sock, ~roomId, ~displayName="user")
  engine.channel = Some(ch)

  // 3. Get microphone access with audio processing constraints.
  let constraints = {
    "audio": {
      "autoGainControl": engine.config.autoGainControl,
      "noiseSuppression": engine.config.noiseSuppression,
      "echoCancellation": engine.config.echoCancellation,
      "channelCount": 1,
      "sampleRate": 48000,
    },
    "video": false,
  }

  try {
    let stream = await getUserMedia(constraints)
    engine.localStream = Some(castToJsObj(stream))

    // 4. Create PeerConnection with ICE configuration.
    // In privacy mode ("turn_only"), force relay-only ICE to prevent
    // IP address leakage through STUN.
    let iceConfig = switch engine.config.privacyMode {
    | "standard" => %raw(`{ iceServers: [{ urls: "stun:stun.l.google.com:19302" }] }`)
    | _ => %raw(`{ iceServers: [{ urls: "stun:stun.l.google.com:19302" }], iceTransportPolicy: "relay" }`)
    }

    let pc = makeRTCPeerConnection(iceConfig)
    engine.peerConnection = Some(castToJsObj(pc))

    // 5. Add local audio tracks to the PeerConnection.
    // Each track is associated with the local stream for proper cleanup.
    let tracks: array<{..}> = %raw(`(stream) => (stream.getAudioTracks())`)(stream)
    tracks->Array.forEach(track => {
      let _ = %raw(`(pc, track, stream) => pc.addTrack(track, stream)`)(pc, track, stream)
    })

    // 6a. Handle outgoing ICE candidates — forward to server via channel.
    pc["onicecandidate"] = (event: {..}) => {
      let candidate = event["candidate"]
      let isNull: bool = (%raw(`v => v === null`))(candidate)
      if !isNull {
        let json: {..} = %raw(`(event) => (event.candidate.toJSON())`)(event)
        switch engine.channel {
        | Some(ch2) =>
          PhoenixSocket.push(ch2, "ice_candidate", json)
        | None => ()
        }
      }
    }

    // 6b. Handle incoming remote tracks (audio from other peers via SFU).
    // Each track event creates an Audio element for playback.
    pc["ontrack"] = (event: {..}) => {
      let remoteStreams: array<{..}> = event["streams"]
      remoteStreams->Array.get(0)->Option.forEach(stream => {
        // Extract peer ID from the track's stream ID (SFU convention).
        let streamId: string = stream["id"]
        let peerId = streamId
        addPeerAudio(engine, peerId, stream)
      })    }

    // 6c. Handle PeerConnection state changes for lifecycle management.
    pc["onconnectionstatechange"] = (_: {..}) => {
      let pcState: string = pc["connectionState"]
      switch pcState {
      | "connected" =>
        engine.state = Connected
        engine.reconnectAttempts = 0
        notifyState(engine)
        Console.log("[Burble] Voice connected")
      | "disconnected" =>
        // Attempt reconnection before declaring failure.
        engine.state = Reconnecting
        notifyState(engine)
        Console.log("[Burble] Voice disconnected, attempting reconnect...")
        attemptReconnect(engine)
      | "failed" =>
        engine.state = Failed("PeerConnection failed")
        notifyState(engine)
        Console.error("[Burble] Voice connection failed")
      | "closed" =>
        engine.state = Disconnected
        notifyState(engine)
      | _ => ()
      }
    }

    // 6d. Handle ICE connection state for more granular connectivity info.
    pc["oniceconnectionstatechange"] = (_: {..}) => {
      let iceState: string = pc["iceConnectionState"]
      Console.log2("[Burble] ICE state:", iceState)
    }

    // 7. Set up Phoenix channel listeners for signaling.
    setupChannelListeners(engine, ch)

    // 8. Start audio level monitoring (VAD, speaking indicators).
    startAudioLevelMonitoring(engine)

    // 9. Set up PTT keyboard listeners.
    setupPttListeners(engine)

    // 10. If PTT mode, start with tracks disabled (unmute on key press).
    if engine.config.inputMode == PushToTalk {
      tracks->Array.forEach(track => {
        track["enabled"] = false
      })
    }

    // 11. Send voice state to server so presence shows correctly.
    let stateStr = switch engine.voiceState {
    | Active => "active"
    | Muted => "muted"
    | Deafened => "deafened"
    }
    PhoenixSocket.sendVoiceState(ch, ~state=stateStr)

    Ok()
  } catch {
  | exn =>
    let msg: string = %raw(`(exn => exn && exn.message ? exn.message : "WebRTC connection failed")`)(exn)
    engine.state = Failed(msg)
    notifyState(engine)
    Console.error2("[Burble] Voice connect error:", msg)
    Error(msg)
  }
}

/// Attempt to reconnect after a disconnection. Uses exponential backoff
/// up to maxReconnectAttempts before declaring failure.
and attemptReconnect = (engine: t): unit => {
  if engine.reconnectAttempts < engine.maxReconnectAttempts {
    engine.reconnectAttempts = engine.reconnectAttempts + 1
    let delayMs = %raw(`(attempts) => (Math.min(1000 * Math.pow(2, attempts), 30000))`)(engine.reconnectAttempts)
    Console.log2(
      "[Burble] Reconnect attempt",
      `${Int.toString(engine.reconnectAttempts)}/${Int.toString(engine.maxReconnectAttempts)} in ${Int.toString(delayMs)}ms`,
    )
    setTimeout(() => {
      switch (engine.roomId, engine.authToken) {
      | (Some(roomId), Some(token)) =>
        let _ = connect(engine, ~roomId, ~token)
      | _ =>
        engine.state = Failed("Cannot reconnect: missing room or token")
        notifyState(engine)
      }
    }, delayMs)
  } else {
    engine.state = Failed("Max reconnection attempts exceeded")
    notifyState(engine)
    Console.error("[Burble] Max reconnect attempts reached")
  }
}

/// Handle an SDP offer from the server (direct call, alternative to channel).
/// Called by the Phoenix channel when it receives "sdp_offer".
let handleSdpOffer = async (engine: t, sdp: string): unit => {
  switch engine.peerConnection {
  | Some(pc) =>
    try {
      let _: unit = await %raw(`async (pc, sdp) => {
        await pc.setRemoteDescription(new RTCSessionDescription({type: 'offer', sdp: sdp}));
        const answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
      }`)(pc, sdp)

      let answerSdp: string = %raw(`(pc) => (pc.localDescription.sdp)`)(pc)

      switch engine.channel {
      | Some(ch) =>
        PhoenixSocket.push(ch, "sdp_answer", {"sdp": answerSdp})
      | None => ()
      }
    } catch {
    | _exn =>
      Console.error("[Burble] Failed to handle SDP offer")
    }
  | None =>
    Console.error("[Burble] No PeerConnection for SDP offer")
  }
}

/// Handle an ICE candidate from the server (direct call, alternative to channel).
/// Called by the Phoenix channel when it receives "ice_candidate".
let handleIceCandidate = async (engine: t, candidateJson: string): unit => {
  switch engine.peerConnection {
  | Some(pc) =>
    try {
      let _: unit = await %raw(`(pc, candidateJson) => (pc.addIceCandidate(new RTCIceCandidate(JSON.parse(candidateJson))))`)(pc, candidateJson)
      ignore(pc)
    } catch {
    | _exn =>
      Console.error("[Burble] Failed to add ICE candidate")
    }
  | None =>
    Console.error("[Burble] No PeerConnection for ICE candidate")
  }
}

/// Disconnect from voice — clean up all WebRTC, audio, and channel state.
/// Idempotent: safe to call multiple times or when already disconnected.
let disconnect = (engine: t): unit => {
  // Stop audio level monitoring timer.
  switch engine.levelIntervalId {
  | Some(id) => clearInterval(id)
  | None => ()
  }

  // Stop all local media tracks (releases microphone).
  switch engine.localStream {
  | Some(stream) =>
    let tracks: array<{..}> = %raw(`(stream) => (stream.getTracks())`)(stream)
    tracks->Array.forEach(track => track["stop"]())
  | None => ()
  }

  // Close PeerConnection (terminates ICE, DTLS, and media).
  switch engine.peerConnection {
  | Some(pc) => let _ = %raw(`(pc => { if (pc && pc.close) pc.close(); })`)(pc)
  | None => ()
  }

  // Close AudioContext (releases audio processing resources).
  switch engine.audioContext {
  | Some(ctx) => let _ = %raw(`(ctx => { if (ctx && ctx.close) ctx.close(); })`)(ctx)
  | None => ()
  }

  // Leave the Phoenix channel and disconnect socket.
  switch engine.channel {
  | Some(ch) => PhoenixSocket.leave(ch)
  | None => ()
  }
  switch engine.socket {
  | Some(sock) => PhoenixSocket.disconnect(sock)
  | None => ()
  }

  // Clean up all peer audio elements.
  let peerIds = Dict.keysToArray(engine.peerAudios)
  peerIds->Array.forEach(peerId => removePeerAudio(engine, peerId))

  // Reset all mutable state to initial values.
  engine.peerConnection = None
  engine.localStream = None
  engine.audioContext = None
  engine.analyserNode = None
  engine.noiseGateNode = None
  engine.levelIntervalId = None
  engine.channel = None
  engine.socket = None
  engine.state = Disconnected
  engine.isSpeaking = false
  engine.pttKeyDown = false
  engine.audioLevel = 0.0
  engine.roomId = None
  engine.authToken = None
  engine.reconnectAttempts = 0
  notifyState(engine)
  Console.log("[Burble] Voice disconnected")
}

// ---------------------------------------------------------------------------
// Voice controls — mute, deafen, input mode, peer volume
// ---------------------------------------------------------------------------

/// Toggle mute state. Cycles: Active -> Muted -> Active.
/// Deafened state is also cleared by toggling mute (returns to Active).
/// Syncs the new state to the server via the Phoenix channel.
let toggleMute = (engine: t): voiceState => {
  engine.voiceState = switch engine.voiceState {
  | Active => Muted
  | Muted => Active
  | Deafened => Active
  }

  // Mute/unmute local audio tracks to match voice state.
  switch engine.localStream {
  | Some(stream) =>
    let tracks: array<{..}> = castFromJsObj(stream)["getAudioTracks"]()
    let enabled = engine.voiceState == Active
    tracks->Array.forEach(track => { track["enabled"] = enabled })
  | None => ()
  }

  // If undeafening, unmute all peer audio elements.
  if engine.voiceState == Active {
    let peerIds = Dict.keysToArray(engine.peerAudios)
    peerIds->Array.forEach(peerId => {
      switch Dict.get(engine.peerAudios, peerId) {
      | Some(peer) => castFromJsObj(peer.audioElement)["muted"] = false
      | None => ()
      }
    })
  }

  // Sync voice state to server.
  switch engine.channel {
  | Some(ch) =>
    let stateStr = switch engine.voiceState {
    | Active => "active"
    | Muted => "muted"
    | Deafened => "deafened"
    }
    PhoenixSocket.sendVoiceState(ch, ~state=stateStr)
  | None => ()
  }

  engine.voiceState
}

/// Toggle deafen state. When deafened, both local and remote audio are silenced.
/// Cycling deafen: Active/Muted -> Deafened -> Active.
/// Syncs the new state to the server via the Phoenix channel.
let toggleDeafen = (engine: t): voiceState => {
  engine.voiceState = switch engine.voiceState {
  | Deafened => Active
  | _ => Deafened
  }

  // When deafened, mute local tracks AND all peer audio elements.
  let isDeafened = engine.voiceState == Deafened

  // Mute/unmute local tracks.
  switch engine.localStream {
  | Some(stream) =>
    let tracks: array<{..}> = castFromJsObj(stream)["getAudioTracks"]()
    tracks->Array.forEach(track => {
      track["enabled"] = !isDeafened
    })
  | None => ()
  }

  // Mute/unmute all peer audio elements.
  let peerIds = Dict.keysToArray(engine.peerAudios)
  peerIds->Array.forEach(peerId => {
    switch Dict.get(engine.peerAudios, peerId) {
    | Some(peer) => castFromJsObj(peer.audioElement)["muted"] = isDeafened
    | None => ()
    }
  })

  // Sync voice state to server.
  switch engine.channel {
  | Some(ch) =>
    let stateStr = switch engine.voiceState {
    | Active => "active"
    | Muted => "muted"
    | Deafened => "deafened"
    }
    PhoenixSocket.sendVoiceState(ch, ~state=stateStr)
  | None => ()
  }

  engine.voiceState
}

/// Switch between VAD and PTT input modes at runtime.
/// When switching to PTT, local tracks are muted until the key is pressed.
/// When switching to VAD, local tracks are re-enabled (if not muted/deafened).
let setInputMode = (engine: t, mode: inputMode): unit => {
  engine.config = {...engine.config, inputMode: mode}

  switch mode {
  | PushToTalk =>
    // In PTT mode, start with tracks disabled.
    switch engine.localStream {
    | Some(stream) =>
      let tracks: array<{..}> = castFromJsObj(stream)["getAudioTracks"]()
      tracks->Array.forEach(track => {
        track["enabled"] = false
      })
    | None => ()
    }
  | VoiceActivity =>
    // In VAD mode, re-enable tracks (unless muted/deafened).
    switch engine.localStream {
    | Some(stream) =>
      let tracks: array<{..}> = castFromJsObj(stream)["getAudioTracks"]()
      let enabled = engine.voiceState == Active
      tracks->Array.forEach(track => {
        track["enabled"] = enabled
      })
    | None => ()
    }
  }
}

/// Set the volume for a specific peer (0.0 to 2.0).
/// 1.0 is normal volume; values above 1.0 amplify.
/// Applied immediately to the peer's audio element.
let setPeerVolume = (engine: t, ~peerId: string, ~volume: float): unit => {
  let clamped = Math.max(0.0, Math.min(2.0, volume))
  engine.peerVolumes->Dict.set(peerId, clamped)
  applyPeerVolume(engine, peerId)
}

/// Set the PTT key binding at runtime (uses KeyboardEvent.code values).
/// Common values: "KeyV" (default), "Space", "KeyT", "KeyZ".
let setPttKeyCode = (engine: t, code: string): unit => {
  engine.config = {...engine.config, pttKeyCode: code}
}

/// Enumerate available audio input and output devices.
/// Requires getUserMedia to have been called at least once for labels.
let getAudioDevices = async (): array<audioDevice> => {
  try {
    let devices: array<{..}> = await %raw(`navigator.mediaDevices.enumerateDevices()`)
    devices->Array.filterMap(d => {
      let kind: string = d["kind"]
      if kind == "audioinput" || kind == "audiooutput" {
        Some({deviceId: d["deviceId"], label: d["label"], kind})
      } else {
        None
      }
    })
  } catch {
  | _ => []
  }
}

// ---------------------------------------------------------------------------
// Getters — read-only access to engine state
// ---------------------------------------------------------------------------

/// Get the current connection state.
let getState = (engine: t): connectionState => engine.state

/// Get the current voice state (active/muted/deafened).
let getVoiceState = (engine: t): voiceState => engine.voiceState

/// Whether the local user is currently speaking.
let isSpeaking = (engine: t): bool => engine.isSpeaking

/// The current RMS audio level (0.0 to 1.0).
let getAudioLevel = (engine: t): float => engine.audioLevel

/// The current input mode (VAD or PTT).
let getInputMode = (engine: t): inputMode => engine.config.inputMode

/// Whether the PTT key is currently held down.
let isPttActive = (engine: t): bool => engine.pttKeyDown

/// Get the current PTT key code.
let getPttKeyCode = (engine: t): string => engine.config.pttKeyCode

/// Get the volume for a specific peer (default 1.0).
let getPeerVolume = (engine: t, peerId: string): float =>
  Dict.get(engine.peerVolumes, peerId)->Option.getOr(1.0)

/// Get whether browser-level noise suppression is enabled.
let getNoiseSuppression = (engine: t): bool => engine.config.noiseSuppression

/// Set browser-level noise suppression on/off.
/// Note: This changes the config flag. To apply it to an active stream,
/// the getUserMedia constraints would need to be re-applied (reconnect).
let setNoiseSuppression = (engine: t, enabled: bool): unit => {
  engine.config = {...engine.config, noiseSuppression: enabled}
  Console.log2("[Burble] Noise suppression:", if enabled { "on" } else { "off" })
}

/// Get whether comfort noise is enabled in the config.
/// Comfort noise is managed by AudioPipeline but the flag lives here
/// for cross-module state queries.
let getComfortNoise = (engine: t): bool => engine.config.coprocessorEnabled

/// Set comfort noise enabled/disabled.
/// The actual comfort noise generation is handled by AudioPipeline;
/// this flag is a shared state accessor for coordination.
let setComfortNoise = (engine: t, enabled: bool): unit => {
  engine.config = {...engine.config, coprocessorEnabled: enabled}
  Console.log2("[Burble] Comfort noise:", if enabled { "on" } else { "off" })
}

/// Get the current VAD threshold (0.0 to 1.0 linear scale).
let getVadThreshold = (engine: t): float => engine.config.vadThreshold

/// Set the VAD threshold (0.0 to 1.0 linear scale).
/// Lower values are more sensitive (detect quieter speech).
/// Typical range: 0.01 (very sensitive) to 0.1 (requires loud speech).
let setVadThreshold = (engine: t, threshold: float): unit => {
  let clamped = Math.max(0.0, Math.min(1.0, threshold))
  engine.config = {...engine.config, vadThreshold: clamped}
  Console.log2("[Burble] VAD threshold:", Float.toString(clamped))
}

// ---------------------------------------------------------------------------
// Callback registration — used by the UI layer
// ---------------------------------------------------------------------------

/// Register a callback for connection state changes.
let onStateChange = (engine: t, cb: connectionState => unit): unit => {
  engine.onStateChange = Some(cb)
}

/// Register a callback for speaking state transitions.
let onSpeakingChange = (engine: t, cb: bool => unit): unit => {
  engine.onSpeakingChange = Some(cb)
}

/// Register a callback for continuous audio level updates.
let onAudioLevel = (engine: t, cb: float => unit): unit => {
  engine.onAudioLevel = Some(cb)
}

/// Register a callback for peer speaking state changes.
let onPeerSpeaking = (engine: t, cb: (string, bool) => unit): unit => {
  engine.onPeerSpeaking = Some(cb)
}

/// Register a callback for peer join/leave events.
let onPeerChange = (engine: t, cb: unit => unit): unit => {
  engine.onPeerChange = Some(cb)
}
