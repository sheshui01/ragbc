.PHONY: run test ledger
run: zig-out/fastbc
	./zig-out/fastbc

src/linux.zig: src/linux.h
	zig translate-c -lc $< > $@.tmp && mv $@.tmp $@

zig-out/fastbc: src/main.zig src/linux.zig
	mkdir -p zig-out
	zig build-exe $< -lc -O ReleaseFast -femit-bin=$@

test: src/linux.zig
	zig test src/main.zig -lc
	zig test src/ledger.zig

zig-out/ledger: src/ledger.zig
	mkdir -p zig-out
	zig build-exe $< -O ReleaseFast -femit-bin=$@

ledger: zig-out/ledger
	./zig-out/ledger 2> ledger.csv.tmp
	python3 summarize.py ledger.csv.tmp > summary.csv.tmp
	mv ledger.csv.tmp ledger.csv
	mv summary.csv.tmp summary.csv
	cat summary.csv
