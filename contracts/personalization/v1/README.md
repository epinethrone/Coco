# Wire contract, version 1

`schema.json` is the shape shared by the app and the host. `semantic.py` and `execution.py` hold the
rules a schema cannot express. Fixtures are invented.

Run in this directory, with OpenSSL 3 and a Swift compiler on `PATH`:

```sh
python -m pip install jsonschema==4.26.0
python -m unittest test_contract test_execution
```

- An error without a verified sender has `scope: null` and reveals nothing about any scope.
- Unknown category values are kept.
- Feedback has three independent dimensions in one `feedback_state`.
- The bundled Swift decoder covers a representative subset; the app's own tests cover the rest.
