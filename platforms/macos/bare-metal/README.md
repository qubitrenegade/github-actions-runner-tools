# macOS bare-metal provider

macOS bare metal is a first-class v1 provider targeting Apple hardware. The
prototype defines and validates its profile shape but does not yet mutate a Mac.
Ordinary Linux-style containers are not a macOS provider because containers
share the host kernel; macOS virtualization, if added later, remains a distinct
Apple-hardware provider.
