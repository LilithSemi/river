lib: {
  pubspecLock = lib.importJSON ../pubspec.lock.json;

  gitHashes = {
    geyser = "sha256-Dbj8iVj6+byhwx9Oysd13M+LNj9cHcF0lGmZypMNltc=";
    harbor = "sha256-3HyEjAgQCORY59btoHCl26fT+lmtevL8bhI6Wx0rT64=";
    harbor_formal = "sha256-3HyEjAgQCORY59btoHCl26fT+lmtevL8bhI6Wx0rT64=";
    rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
  };
}
