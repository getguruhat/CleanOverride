CXX := clang++
CXXFLAGS := -ObjC++ -fobjc-arc -std=c++17 -O2 -Wall -Wextra
FRAMEWORKS := -framework AppKit -framework ApplicationServices -framework CoreAudio -framework CoreFoundation -framework CoreGraphics -framework Foundation
LDFLAGS := -Wl,-sectcreate,__TEXT,__info_plist,Info.plist $(FRAMEWORKS)

BIN := build/cleanoverride
SRC := src/main.mm

.PHONY: all build clean enable disable status install uninstall

all: build

build: $(BIN)

$(BIN): $(SRC) Info.plist
	@mkdir -p build
	$(CXX) $(CXXFLAGS) $(SRC) -o $(BIN) $(LDFLAGS)

enable: build
	@bash cleanoverride.sh enable

disable:
	@bash cleanoverride.sh disable

status:
	@bash cleanoverride.sh status

install: build
	@bash cleanoverride.sh enable

uninstall:
	@bash cleanoverride.sh uninstall

clean:
	rm -rf build
