- Scaffold Verify no longer reports a false mismatch on a correctly generated project: `check-golden.sh --tree` compares each
  template file as the stack receives it (`# tc-only:` blocks resolved), formats `knip.jsonc` before comparing, and accepts
  the guide's own edits to the Vite wordmark and the FastAPI env example.
