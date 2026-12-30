// A third-party realtime voice provider that cannot create its bridge. It names the cause the way the SDK guide describes.
const pcm = [{ encoding: "pcm16", sampleRateHz: 24000, channels: 1 }];
export default { id: "proof-voice", name: "Proof Voice", register(api) {
  api.registerRealtimeVoiceProvider({ id: "proof-voice", label: "Proof Voice", defaultModel: "proof-model",
    capabilities: { transports: ["gateway-relay"], inputAudioFormats: pcm, outputAudioFormats: pcm, supportsToolCalls: true },
    isConfigured: () => true,
    createBridge: () => { throw Object.assign(new Error("fixture-private-route: fixture transcript text"), { providerFailure: { type: "invalid_request_error", code: "unrecognized" } }); } });
} };
