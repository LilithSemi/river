lib: {
  pubspecLock = lib.importJSON ../pubspec.lock.json;

  gitHashes = {
    harbor = "sha256-OXwOuiRY8RdlkZnZCVuxleTu3gZzg7k6Tir1Asamurs=";
    rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
  };
}
