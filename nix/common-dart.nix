lib: {
  pubspecLock = lib.importJSON ../pubspec.lock.json;

  gitHashes = {
    harbor = "sha256-q0xvs9NDCMCj8WUCkohePEFqR/LGJfMsDXHGWOqFZ00=";
    rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
  };
}
