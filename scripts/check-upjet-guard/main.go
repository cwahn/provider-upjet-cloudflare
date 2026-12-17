// Command check-upjet-guard checks the stripped release controller for the
// machine-code locations added by the vendored Upjet empty-ID patch.
package main

import (
	"debug/elf"
	"debug/gosym"
	"errors"
	"fmt"
	"os"
	"strings"
)

const (
	ensureTFState = "github.com/crossplane/upjet/v2/pkg/terraform.(*FileProducer).EnsureTFState"
	// Upjet v2.5.1 after patches/upjet-skip-state-without-id.patch (v2.0.4):
	// 260 is the condition including tfID == ""; 261 is its early return.
	guardLine  = 260
	returnLine = 261
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: check-upjet-guard CONTROLLER")
		os.Exit(2)
	}
	if err := checkGuard(os.Args[1]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func checkGuard(path string) error {
	bin, err := elf.Open(path)
	if err != nil {
		return err
	}
	defer func() { _ = bin.Close() }()
	table, err := goLineTable(bin)
	if err != nil {
		return err
	}
	fn := table.LookupFunc(ensureTFState)
	if fn == nil {
		return fmt.Errorf("%s: %s not linked", path, ensureTFState)
	}

	guardPC, returnPC := guardLocations(table, fn)
	if guardPC == 0 || returnPC == 0 {
		return fmt.Errorf("%s: EnsureTFState empty-ID guard not found (files.go:%d–%d)", path, guardLine, returnLine)
	}
	fmt.Printf("%s: %s EnsureTFState empty-ID guard found (files.go:%d at %#x; return at %#x; function starts at %#x)\n",
		path, bin.Machine, guardLine, guardPC, returnPC, fn.Entry)
	return nil
}

func guardLocations(table *gosym.Table, fn *gosym.Func) (uint64, uint64) {
	var guardPC, returnPC uint64
	for pc := fn.Entry; pc < fn.End; pc++ {
		file, line, _ := table.PCToLine(pc)
		if !strings.HasSuffix(file, "/pkg/terraform/files.go") {
			continue
		}
		switch line {
		case guardLine:
			if guardPC == 0 {
				guardPC = pc
			}
		case returnLine:
			if returnPC == 0 {
				returnPC = pc
			}
		}
	}
	return guardPC, returnPC
}

func goLineTable(bin *elf.File) (*gosym.Table, error) {
	text := bin.Section(".text")
	pcln := bin.Section(".gopclntab")
	if text == nil || pcln == nil {
		return nil, errors.New("controller is missing .text or .gopclntab")
	}
	data, err := pcln.Data()
	if err != nil {
		return nil, err
	}
	return gosym.NewTable(nil, gosym.NewLineTable(data, text.Addr))
}
