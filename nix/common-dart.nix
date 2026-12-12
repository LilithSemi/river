lib: {
  pubspecLock = lib.importJSON ../pubspec.lock.json;

  gitHashes = {
    harbor = "sha256-ncWk58MivwaLjJCNyaeqoM7qLzs6HuP95WMdiVfAL4o=";
    rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
  };
}
