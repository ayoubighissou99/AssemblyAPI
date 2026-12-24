.PHONY: build rust asm clean

build: rust asm

rust:
	cargo build --quiet --release --manifest-path rust/Cargo.toml

asm: asm/build/server

# The data tables are generated from the CSV files, then assembled with the server.
asm/build/data.s: asm/gen_data.py data/flights.csv data/directions.csv
	mkdir -p asm/build
	python3 asm/gen_data.py > $@

asm/build/server: asm/server.s asm/build/data.s
	clang -o $@ asm/server.s asm/build/data.s

clean:
	rm -rf asm/build rust/target
