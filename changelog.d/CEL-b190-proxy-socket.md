### Fixed
- A test that opts in to a named host reaches that host's proxy from its own namespace only: the proxy's socket, port file and log sit in a folder that no other test can see, under bubblewrap and unshare alike (b190).
- A test that names a loopback name beside an outside host keeps the loopback name in NO_PROXY, so it is reached directly, while the outside host still goes through the proxy (b190).
- The test fence's probe also tries the box's ports on its tailnet address, so those ports are shown refused inside the fence as the loopback ports are (b190).
- CONTRIBUTING says that every test run pays the outside probes once, before its first test, and how long each can take (b190).
