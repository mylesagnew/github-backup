# Convert `shellcheck -f json1` output to SARIF 2.1.0 for GitHub code scanning.
def level: if . == "error" then "error" elif . == "warning" then "warning" else "note" end;
{
  "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
  version: "2.1.0",
  runs: [{
    tool: { driver: {
      name: "ShellCheck",
      informationUri: "https://www.shellcheck.net",
      rules: ([.comments[] | "SC\(.code)"] | unique | map({
        id: ., helpUri: "https://www.shellcheck.net/wiki/\(.)"
      }))
    }},
    results: [.comments[] | {
      ruleId: "SC\(.code)",
      level: (.level | level),
      message: { text: .message },
      locations: [{ physicalLocation: {
        artifactLocation: { uri: .file },
        region: { startLine: .line, startColumn: .column,
                  endLine: .endLine, endColumn: .endColumn }
      }}]
    }]
  }]
}
