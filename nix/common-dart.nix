lib: {
  pubspecLock = lib.importJSON ../pubspec.lock.json;

  gitHashes = {
    harbor = "sha256-c3ha7wXPZW0guyLF5d5blBlsdloFcL3nSRyfnp8f7mY=";
    rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
  };
}
