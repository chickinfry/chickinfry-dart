The loopback TLS certificate chain, CA, and key are disposable test data
generated with Node's built-in crypto module by `node test/fixtures/generate.cjs`.
The HTTP test regenerates them before use, and the generated files are not
committed. The test CA expires in 2049; each server certificate is valid for
one year and covers only 127.0.0.1. Never use a generated test key as
deployment credentials. Only the TLS tests trust the CA, in those test
isolates' security contexts.

`input-structure.json` is copied without changes from
`generate/testdata/input-structure.json` at commit
`b6e72b351f01528781fb3d1591ee49d9ad350216` (CLI PR #308).
Keep it byte-identical to the shared CLI fixture when that change is merged.
