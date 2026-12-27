#!/usr/bin/env bash
# Run after scripts/bootstrap.sh. The proof is separate from the app and packet provider.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
source_dir=$root/.build/RIPDPI
workspace=$source_dir/native/rust
package=$workspace/crates/apple/ripdpi-ios-proof/swift
: "${RIPDPI_IOS_SIMULATOR:?Set RIPDPI_IOS_SIMULATOR to an available iPhone simulator UUID}"
test "$(git -C "$source_dir" rev-parse HEAD)" = "$(cat RipdpiKit.revision)"
test -z "$(git -C "$source_dir" status --porcelain -- native/rust scripts/native/ios-proof.sh)"
(cd "$workspace" && bash ../../scripts/ci/cargo-guarded.sh cargo test --locked -p ripdpi-ios-proof --no-fail-fast)
bash "$source_dir/scripts/native/ios-proof.sh"

# Test the exact Swift wrapper and binary that passed the upstream device link.
stage=$(mktemp -d "$root/.build/trojan.XXXXXX")
server=""
cleanup() {
    if [[ -n $server ]]; then
        kill "$server" 2>/dev/null || true
        wait "$server" 2>/dev/null || true
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir -p "$stage/Tests/RipdpiIosProofTests" "$stage/build"
cp -R "$package/Package.swift" "$package/Sources" "$stage/"
cp ProofTests/TrojanFailureTests.swift "$stage/Tests/RipdpiIosProofTests/"
ln -s "$package/build/RipdpiIosProofFFI.xcframework" "$stage/build/RipdpiIosProofFFI.xcframework"
password=$(uuidgen)
"${CARGO_TARGET_DIR:-$workspace/target}/debug/examples/trojan_loopback" "$password" "$stage/ca.pem" > "$stage/ready" &
server=$!
for _ in {1..100}; do
    [[ -s $stage/ready ]] && break
    sleep 0.1
done
read -r port target_port server_name < "$stage/ready"
cd "$stage"
TEST_RUNNER_RIPDPI_PROOF_PORT="$port" \
TEST_RUNNER_RIPDPI_PROOF_TARGET_PORT="$target_port" \
TEST_RUNNER_RIPDPI_PROOF_SERVER_NAME="$server_name" \
TEST_RUNNER_RIPDPI_PROOF_PASSWORD="$password" \
TEST_RUNNER_RIPDPI_PROOF_CERTIFICATE_PEM_PATH="$stage/ca.pem" \
xcodebuild test -scheme RipdpiIosProof -destination "platform=iOS Simulator,id=$RIPDPI_IOS_SIMULATOR" \
    -derivedDataPath "$root/.build/trojan-tests" -jobs 4 -parallel-testing-enabled NO \
    | tee "$root/.build/trojan-tests.log"
grep -q "Test Suite 'TrojanFailureTests' passed" "$root/.build/trojan-tests.log"
