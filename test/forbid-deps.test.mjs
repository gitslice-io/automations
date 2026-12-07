import test from "node:test";
import assert from "node:assert/strict";

import forbidDeps, {
  extractDependencies,
  evaluateFileDependencies,
  matchGlob,
  parseRules,
} from "../workers/forbid-deps.js";

function makeMockGs({ files = {}, changeset = null } = {}) {
  const outputs = {};
  const checks = [];
  const failures = [];
  let readCount = 0;

  return {
    files: {
      async read(path) {
        readCount++;
        return Object.prototype.hasOwnProperty.call(files, path) ? files[path] : null;
      },
    },
    changeset: {
      async get() {
        return changeset;
      },
    },
    checks: {
      async create(fields) {
        const record = { id: `chk_${checks.length + 1}`, ...fields };
        checks.push(record);
        return record;
      },
    },
    async setOutput(k, v) {
      outputs[k] = String(v);
    },
    async fail(msg) {
      failures.push(String(msg));
    },
    _outputs: outputs,
    _checks: checks,
    _failures: failures,
    _readCount: () => readCount,
  };
}

test("matchGlob handles **, *, braces, and baseFolder resolution", () => {
  assert.equal(matchGlob("cli/**", "/gitslice/src/cli/cmd/gs/main.go", "/gitslice/src"), true);
  assert.equal(matchGlob("cli/**", "/gitslice/src/server/main.go", "/gitslice/src"), false);
  assert.equal(matchGlob("**/testdata/**", "/gitslice/src/cli/testdata/a.go", "/gitslice/src"), true);
  assert.equal(matchGlob("{cli,client}/**", "/gitslice/src/client/cache/c.go", "/gitslice/src"), true);
  assert.equal(matchGlob("cli/*.go", "/gitslice/src/cli/root.go", "/gitslice/src"), true);
  assert.equal(matchGlob("cli/*.go", "/gitslice/src/cli/sub/root.go", "/gitslice/src"), false);
});

test("extractDependencies parses Go imports and ignores comments and similar prefixes", () => {
  const src = `package cli

// import "gitslice.io/gitslice/server/postgres"
/*
import "gitslice.io/gitslice/vfs"
*/
import (
	"fmt"
	srv "gitslice.io/gitslice/server/service"
	"gitslice.io/gitslice/serverless/helper"
)
import "gitslice.io/gitslice/vfs/blame"
`;
  const rules = parseRules(
    {
      from: "cli/**",
      forbid: "gitslice.io/gitslice/server\ngitslice.io/gitslice/vfs",
      reason: "CLI must stay decoupled from server and vfs",
    },
    "/gitslice/src",
  );
  const violations = evaluateFileDependencies("/gitslice/src/cli/cmd.go", src, rules);
  assert.equal(violations.length, 2);
  assert.equal(violations[0].spec, "gitslice.io/gitslice/server/service");
  assert.equal(violations[0].line, 9);
  assert.equal(violations[1].spec, "gitslice.io/gitslice/vfs/blame");
  assert.equal(violations[1].line, 12);
});

test("extractDependencies parses go.mod require and relative replace paths", () => {
  const goMod = `module gitslice.io/gitslice/cli

go 1.24

require (
	gitslice.io/gitslice/core v0.1.0
	gitslice.io/gitslice/vfs v0.1.0
)

replace (
	gitslice.io/gitslice/core => ../core
	gitslice.io/gitslice/vfs => ../vfs
)
`;
  const rules = parseRules({ from: "cli/**", forbid: "/gitslice/src/vfs, gitslice.io/gitslice/vfs" }, "/gitslice/src");
  const violations = evaluateFileDependencies("/gitslice/src/cli/go.mod", goMod, rules);
  assert.equal(violations.length, 3); // require + replace lhs + replace rhs ../vfs
  assert.ok(violations.some((v) => v.resolvedPath === "/gitslice/src/vfs" && v.line === 12));
});

test("extractDependencies resolves TypeScript/JavaScript relative imports and package.json file deps", () => {
  const ts = `// import { x } from "../../server/secret";
import type {
  User,
} from "../../server/auth";
export { helper } from "./local";
const mod = await import("../../server/db");
const legacy = require("@acme/internal/keys");
`;
  const rules = parseRules(
    {
      from: "web/**",
      forbid: "/acme/server\n@acme/internal",
    },
    "/acme",
  );
  const violations = evaluateFileDependencies("/acme/web/src/page.ts", ts, rules);
  assert.equal(violations.length, 3);
  assert.equal(violations[0].resolvedPath, "/acme/server/auth");
  assert.equal(violations[0].line, 4);
  assert.equal(violations[1].resolvedPath, "/acme/server/db");
  assert.equal(violations[1].line, 6);
  assert.equal(violations[2].spec, "@acme/internal/keys");
  assert.equal(violations[2].line, 7);

  const pkgJson = `{
  "name": "web",
  "dependencies": {
    "shared": "file:../server/sdk",
    "react": "^19.0.0"
  }
}`;
  const pkgViolations = evaluateFileDependencies("/acme/web/package.json", pkgJson, rules);
  assert.equal(pkgViolations.length, 1);
  assert.equal(pkgViolations[0].resolvedPath, "/acme/server/sdk");
  assert.equal(pkgViolations[0].line, 4);
});

test("extractDependencies handles Python relative/absolute imports and ignores docstrings", () => {
  const py = `"""
from ..server import db
"""
# import internal_secret
import os, billing.core as bc
from ..server.store import Repo
from .. import server, utils
`;
  const rules = parseRules({ from: "client/**", forbid: "/acme/server\nbilling" }, "/acme");
  const violations = evaluateFileDependencies("/acme/client/run.py", py, rules);
  assert.equal(violations.length, 3);
  assert.equal(violations[0].spec, "billing.core");
  assert.equal(violations[0].line, 5);
  assert.equal(violations[1].resolvedPath, "/acme/server/store");
  assert.equal(violations[1].line, 6);
  assert.equal(violations[2].resolvedPath, "/acme/server");
  assert.equal(violations[2].line, 7);
});

test("extractDependencies resolves multi-level Python relative imports accurately", () => {
  const py = `from ...server.store import Repo\n`;
  const deps = extractDependencies("/acme/client/app/run.py", py);
  assert.equal(deps.length, 1);
  assert.equal(deps[0].resolvedPath, "/acme/server/store");
});

test("extractDependencies handles Rust use and Cargo.toml path dependencies", () => {
  const rs = `// use secret_crate::token;
use server_core::db::Pool;
extern crate billing_priv;
`;
  const cargo = `[package]
name = "cli"

[dependencies]
server_core = { path = "../server/core" }
serde = "1.0"
`;
  const rules = parseRules({ from: "cli/**", forbid: "/acme/server\nbilling_priv\nserver_core" }, "/acme");
  const rsViol = evaluateFileDependencies("/acme/cli/src/main.rs", rs, rules);
  assert.equal(rsViol.length, 2);
  const cargoViol = evaluateFileDependencies("/acme/cli/Cargo.toml", cargo, rules);
  assert.equal(cargoViol.length, 1);
  assert.equal(cargoViol[0].resolvedPath, "/acme/server/core");
});

test("onEvent evaluates rules_json, respects allow and include_tests, and posts gs.checks annotations", async () => {
  const event = {
    event: "changeset.updated",
    folder: "/gitslice/src",
    changeset: { id: "cs_1" },
    inputs: {
      rules_json: JSON.stringify([
        {
          name: "cli-no-server-vfs",
          from: ["cli/**", "client/**"],
          forbid: ["gitslice.io/gitslice/server", "gitslice.io/gitslice/vfs"],
          allow: ["cli/testdata/**"],
          reason: "CLI and client modules must not import server or vfs",
        },
        {
          name: "service-no-postgres",
          from: "server/service/**",
          forbid: "gitslice.io/gitslice/server/postgres",
          reason: "server/service must depend on server/storage interfaces, not postgres",
        },
      ]),
      include_tests: "false",
      severity: "error",
      check_name: "dependency-boundaries",
    },
  };

  const gs = makeMockGs({
    changeset: {
      id: "cs_1",
      currentPatchsetId: "ps_2",
      patchsets: [
        {
          id: "ps_2",
          fileEdits: [
            { path: "/gitslice/src/cli/bad.go", op: "upsert" },
            { path: "/gitslice/src/cli/bad_test.go", op: "upsert" },
            { path: "/gitslice/src/cli/testdata/fixture.go", op: "upsert" },
            { path: "/gitslice/src/cli/deleted.go", op: "delete" },
            { path: "/gitslice/src/server/service/ok.go", op: "upsert" },
          ],
        },
      ],
    },
    files: {
      "/gitslice/src/cli/bad.go": `package cli\nimport "gitslice.io/gitslice/vfs"\n`,
      "/gitslice/src/cli/bad_test.go": `package cli\nimport "gitslice.io/gitslice/vfs"\n`,
      "/gitslice/src/cli/testdata/fixture.go": `package testdata\nimport "gitslice.io/gitslice/server"\n`,
      "/gitslice/src/server/service/ok.go": `package service\nimport "gitslice.io/gitslice/vfs"\n`,
    },
  });

  await forbidDeps.onEvent(event, gs);

  // Only cli/bad.go and server/service/ok.go should have been read (tests, testdata, and deletes skipped).
  assert.equal(gs._readCount(), 2);
  assert.equal(gs._outputs.violations_count, "1");
  assert.equal(gs._outputs.status, "failed");
  assert.equal(gs._checks.length, 1);
  assert.equal(gs._checks[0].name, "dependency-boundaries");
  assert.equal(gs._checks[0].status, "failed");
  assert.equal(gs._checks[0].annotations.length, 1);
  assert.equal(gs._checks[0].annotations[0].path, "/gitslice/src/cli/bad.go");
  assert.equal(gs._checks[0].annotations[0].startLine, 2);
  assert.equal(gs._checks[0].annotations[0].level, "failure");
  // When reporting via gs.checks, do not call gs.fail() redundantly.
  assert.equal(gs._failures.length, 0);
});

test("onEvent calls gs.fail on push violations without check_name and respects severity=warn & max_files", async () => {
  const pushEvent = {
    event: "push",
    folder: "/gitslice/src",
    commit: {
      changed_paths: [
        "/gitslice/src/cli/a.go",
        "/gitslice/src/cli/b.go",
        "/gitslice/src/cli/c.go",
      ],
    },
    inputs: {
      from: "cli/**",
      forbid: "gitslice.io/gitslice/server",
      severity: "error",
      max_files: "2",
    },
  };
  const gs = makeMockGs({
    files: {
      "/gitslice/src/cli/a.go": `package cli\nimport "gitslice.io/gitslice/server/postgres"\n`,
      "/gitslice/src/cli/b.go": `package cli\nimport "fmt"\n`,
      "/gitslice/src/cli/c.go": `package cli\nimport "gitslice.io/gitslice/server/service"\n`,
    },
  });

  await forbidDeps.onEvent(pushEvent, gs);
  assert.equal(gs._readCount(), 2);
  assert.equal(gs._outputs.checked_files, "2");
  assert.equal(gs._outputs.skipped_files, "1");
  assert.equal(gs._outputs.truncated, "true");
  assert.equal(gs._outputs.violations_count, "1");
  assert.equal(gs._failures.length, 1);

  // Warn mode does not fail the run or check.
  const warnEvent = {
    ...pushEvent,
    inputs: { ...pushEvent.inputs, severity: "warn", max_files: "10" },
  };
  const warnGs = makeMockGs({
    files: {
      "/gitslice/src/cli/a.go": `package cli\nimport "gitslice.io/gitslice/server/postgres"\n`,
      "/gitslice/src/cli/b.go": `package cli\nimport "fmt"\n`,
      "/gitslice/src/cli/c.go": `package cli\nimport "gitslice.io/gitslice/server/service"\n`,
    },
  });
  await forbidDeps.onEvent(warnEvent, warnGs);
  assert.equal(warnGs._outputs.status, "warned");
  assert.equal(warnGs._outputs.violations_count, "2");
  assert.equal(warnGs._failures.length, 0);
});
