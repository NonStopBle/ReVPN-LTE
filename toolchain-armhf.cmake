# Cross-compile ReVPN for the 4G modem (ARMv7 / armhf, 32-bit userspace).
# Use with the Debian/Ubuntu package g++-arm-linux-gnueabihf.
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR arm)

set(CMAKE_C_COMPILER   arm-linux-gnueabihf-gcc)
set(CMAKE_CXX_COMPILER arm-linux-gnueabihf-g++)

# The modem runs Android (Bionic libc), not glibc, so a dynamically-linked
# glibc binary would fail to find its loader (/lib/ld-linux-armhf.so.3) at
# runtime. Link FULLY STATIC: glibc + libstdc++ + libgcc are all baked in, and
# the result runs on the Android kernel with no userspace dependencies. This is
# also the smallest, most portable option for a throwaway embedded target.
set(CMAKE_EXE_LINKER_FLAGS_INIT "-static -static-libstdc++ -static-libgcc")

# Only search the cross toolchain's sysroot for libs/headers, never the host's.
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
