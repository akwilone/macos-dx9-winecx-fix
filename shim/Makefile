CC ?= clang
ARCH_FLAGS ?= -arch x86_64
CFLAGS ?= -O2 -Wall -Wextra -Werror
TARGET := libMoltenVK.dylib

.PHONY: all clean

all: $(TARGET)

$(TARGET): moltenvk_proc_shim.c
	$(CC) $(ARCH_FLAGS) -shared $(CFLAGS) \
		-install_name @rpath/libMoltenVK.dylib \
		-o $@ $<
	codesign -f -s - $@

clean:
	rm -f $(TARGET)
