lib: {
  pubspecLock = lib.importJSON ../pubspec.lock.json;

  gitHashes = {
    harbor = "sha256-aK9FsSYI61+k96V9jXOCv+M8CNNzoju6j2SEqdLmkMM=";
    rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
  };
}
