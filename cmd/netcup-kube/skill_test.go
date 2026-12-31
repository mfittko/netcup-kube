package main

import (
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/spf13/cobra"
)

var (
	// skillCommand matches a code span that starts with a command. The name ends before the first
	// placeholder, flag or other word that is not lowercase.
	skillCommand = regexp.MustCompile("`(netcup-kube(?: [a-z][a-z-]*)*)(?: [^a-z`][^`]*)?`")
	// actionList matches the actions that a command takes as an argument, for example "tunnel [start|stop|status]".
	actionList = regexp.MustCompile(`\[([a-z]+(?:\|[a-z]+)+)\]`)
)

func skillCommands(skill string) []string {
	var names []string
	for _, match := range skillCommand.FindAllStringSubmatch(skill, -1) {
		names = append(names, match[1])
	}
	slices.Sort(names)
	return slices.Compact(names)
}

func cliCommands(cmd *cobra.Command) []string {
	names := []string{cmd.CommandPath()}
	if list := actionList.FindStringSubmatch(cmd.Use); list != nil {
		for _, action := range strings.Split(list[1], "|") {
			names = append(names, cmd.CommandPath()+" "+action)
		}
	}
	for _, sub := range cmd.Commands() {
		if cmd.HasParent() || sub.Name() != "help" && sub.Name() != "completion" { // Cobra generates these two.
			names = append(names, cliCommands(sub)...)
		}
	}
	slices.Sort(names)
	return names
}

func TestSkillNamesEachCommand(t *testing.T) {
	data, err := os.ReadFile("../../.claude/skills/netcup-kube/SKILL.md")
	if err != nil {
		t.Fatal(err)
	}
	skill, want := string(data), cliCommands(rootCmd)
	for _, name := range []string{"netcup-kube app stop", "netcup-kube target verify", "netcup-kube ssh tunnel start"} {
		if !slices.Contains(want, name) {
			t.Errorf("the command tree does not hold %q", name)
		}
	}
	if got := skillCommands(skill); !slices.Equal(got, want) {
		t.Fatalf("the skill must name exactly the commands of the CLI\nskill: %q\nCLI:   %q", got, want)
	}

	// The same words outside a code span do not count as the command.
	for i, name := range want {
		prose := skillCommand.ReplaceAllStringFunc(skill, func(span string) string {
			if skillCommand.FindStringSubmatch(span)[1] == name {
				return strings.Trim(span, "`")
			}
			return span
		})
		if got := skillCommands(prose); !slices.Equal(got, slices.Delete(slices.Clone(want), i, i+1)) {
			t.Errorf("a skill without the command %q is not detected: %q", name, got)
		}
	}
}
