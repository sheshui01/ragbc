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
	zig test src/settlement.zig

zig-out/ledger: src/ledger.zig src/network.zig
	mkdir -p zig-out
	zig build-exe $< -O ReleaseFast -femit-bin=$@

ledger: zig-out/ledger
	./zig-out/ledger 2> network.csv.tmp
	python3 summarize.py network.csv.tmp > network_summary.csv.tmp
	mv network.csv.tmp network.csv
	mv network_summary.csv.tmp network_summary.csv
	cat network_summary.csv

.PHONY: settlement
zig-out/settlement: src/settlement.zig src/network.zig src/ledger.zig
	mkdir -p zig-out
	zig build-exe $< -O ReleaseFast -femit-bin=$@

settlement: zig-out/settlement
	./zig-out/settlement 2> settlement.csv.tmp
	python3 settlement_summary.py settlement.csv.tmp > settlement_summary.csv.tmp
	mv settlement.csv.tmp settlement.csv
	mv settlement_summary.csv.tmp settlement_summary.csv
