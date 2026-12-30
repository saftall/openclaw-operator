// A CLI backend whose command is still working when the next request arrives. A command line run cannot be steered.
export default { id: "proof-cli", name: "Proof CLI", register(api) {
  api.registerCliBackend({ id: "proof-cli", modelProvider: "proof-cli", config: { command: "/bin/sh", args: ["-c", "sleep 120; echo done"], output: "text", input: "arg", sessionMode: "none", serialize: true } });
} };
