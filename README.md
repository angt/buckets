# buckets

Sync files and directories with
[Hugging Face buckets](https://huggingface.co/docs/hub/storage-buckets).

## Build

Use Zig 0.17.1 on the machine where you'll run `buckets`.
This builds for your CPU and installs the binary in `~/.local/bin`.

    zig build -Doptimize=ReleaseFast --prefix ~/.local

## Usage

Set `HF_TOKEN` or run `hf auth login`. You can pull a public bucket
without signing in by using `hf://owner/name`.

```text
buckets push BUCKET [PATH...]
buckets pull BUCKET [PATH...]
```

```sh
buckets push toto                  # Upload ./toto/ to your toto bucket
buckets pull toto                  # Download your toto bucket into ./toto/
buckets push toto tata             # Keep the tata/ directory inside toto
buckets push toto-test toto/.      # Upload the contents of toto/ to the bucket root
buckets pull toto-test backup/.    # Restore the bucket into ./backup/
buckets pull hf://alice/models config.json weights
```

Push accepts regular files and directories. It rejects explicitly named symlinks
and special files and skips them when walking a directory.

Push creates missing buckets as private. Both commands keep destination-only files.
For files on both sides, the source wins even if the destination is newer.
By default, matching sizes and modification times less than 1 ms apart count
as unchanged. Use `--checksum` if different contents can share those values.

- `--dry-run` previews changes.
- `--checksum` compares file contents instead of size and modification time.
- `--no-cache` disables caching.
- `--` ends option parsing so you can pass names starting with `-`.
