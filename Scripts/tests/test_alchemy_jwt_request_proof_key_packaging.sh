#!/bin/sh

set -eu

tests_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository_directory=$(CDPATH= cd -- "$tests_directory/../.." && pwd)
project_file="$repository_directory/Wallet.xcodeproj/project.pbxproj"
publish_script="$repository_directory/Scripts/asc/publish.sh"

test_root=$(
    /usr/bin/mktemp -d \
        "${TMPDIR:-/tmp}/alchemy-jwt-proof-packaging-tests.XXXXXX"
)
test_root=$(CDPATH= cd -- "$test_root" && /bin/pwd -P)
logs_directory="$test_root/logs"
/bin/mkdir -p "$logs_directory"
trap '/bin/rm -rf "$test_root"' 0 1 2 15

valid_key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
other_key=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA
valid_fingerprint=$(
    printf '%s' "$valid_key" | /usr/bin/shasum -a 256
)
valid_fingerprint=${valid_fingerprint%% *}
other_fingerprint=$(
    printf '%s' "$other_key" | /usr/bin/shasum -a 256
)
other_fingerprint=${other_fingerprint%% *}

fixture_scripts_directory="$test_root/fixture/Scripts"
/bin/mkdir -p "$fixture_scripts_directory"
for fixture_script in \
    validate_alchemy_jwt_request_proof_key.sh \
    bundle_alchemy_jwt_request_proof_key.sh \
    assert_bundled_alchemy_jwt_request_proof_key.sh \
    release_bundle_validation.sh \
    alchemy_jwt_request_proof_key_common.sh \
    alchemy_login_keychain_supervisor.pl
do
    /bin/cp \
        "$repository_directory/Scripts/$fixture_script" \
        "$fixture_scripts_directory/$fixture_script"
done
printf '%s\n' \
    '' \
    'alchemy_jwt_request_proof_key_run_keychain_supervisor() {' \
    '    return 1' \
    '}' \
    >> "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
/bin/chmod 0755 \
    "$fixture_scripts_directory/validate_alchemy_jwt_request_proof_key.sh" \
    "$fixture_scripts_directory/bundle_alchemy_jwt_request_proof_key.sh" \
    "$fixture_scripts_directory/assert_bundled_alchemy_jwt_request_proof_key.sh"
printf '%s\n' "$valid_fingerprint" \
    > "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"

validator="$fixture_scripts_directory/validate_alchemy_jwt_request_proof_key.sh"
bundler="$fixture_scripts_directory/bundle_alchemy_jwt_request_proof_key.sh"
artifact_validator="$fixture_scripts_directory/assert_bundled_alchemy_jwt_request_proof_key.sh"
fixture_codesign="$test_root/codesign"
printf '%s\n' \
    '#!/bin/sh' \
    'bundle=' \
    'bundle_contents=' \
    'entitlements=false' \
    'for argument in "$@"; do' \
    '    bundle=$argument' \
    '    [ "$argument" = --entitlements ] && entitlements=true' \
    'done' \
    'if [ -d "$bundle/Contents" ]; then' \
    '    bundle_contents="$bundle/Contents"' \
    'else' \
    '    bundle_contents="$bundle"' \
    'fi' \
    'case "${1:-}" in' \
    '    --verify)' \
    '        [ ! -e "$bundle_contents/InvalidSignature" ]' \
    '        ;;' \
    '    -d)' \
    '        if [ "$entitlements" = true ]; then' \
    '            entitlements_file="$bundle_contents/SignedEntitlements.plist"' \
    '            [ -f "$entitlements_file" ] || exit 1' \
    '            /bin/cat "$entitlements_file"' \
    '            exit' \
    '        fi' \
    '        team_file="$bundle_contents/SigningTeam"' \
    '        [ -f "$team_file" ] || exit 1' \
    '        IFS= read -r team < "$team_file" || exit 1' \
    '        [ -n "$team" ] || exit 1' \
    '        printf "TeamIdentifier=%s\n" "$team" >&2' \
    '        ;;' \
    '    *) exit 64 ;;' \
    'esac' \
    > "$fixture_codesign"
/bin/chmod 0755 "$fixture_codesign"
FIXTURE_CODESIGN="$fixture_codesign" /usr/bin/perl -pi -e '
    s{\Q/usr/bin/codesign\E}{$ENV{FIXTURE_CODESIGN}}g
' "$fixture_scripts_directory/release_bundle_validation.sh"
last_stdout=""
last_stderr=""

fail() {
    printf '%s\n' "FAIL: $1" >&2
    exit 1
}

assert_empty_file() {
    [ ! -s "$1" ] || fail "$2"
}

assert_file_contents() {
    expected=$1
    path=$2
    description=$3
    expected_file="$test_root/expected"
    printf '%s' "$expected" > "$expected_file"
    /usr/bin/cmp -s "$expected_file" "$path" || fail "$description"
}

keychain_supervisor="$fixture_scripts_directory/alchemy_login_keychain_supervisor.pl"
supervisor_fake="$test_root/keychain-supervisor-fake.pl"
printf '%s\n' \
    '#!/usr/bin/perl' \
    'use strict;' \
    'use warnings;' \
    'my $mode = shift @ARGV // exit 64;' \
    'if ($mode eq "success") {' \
    '    my $log = shift @ARGV // exit 64;' \
    '    keys(%ENV) == 0 or exit 65;' \
    '    open(my $handle, ">", $log) or exit 66;' \
    '    print {$handle} join("\n", @ARGV), "\n" or exit 67;' \
    '    close($handle) or exit 68;' \
    '    print STDOUT "keychain-secret\n" or exit 69;' \
    '    exit 0;' \
    '}' \
    'if ($mode eq "fd-check") {' \
    '    open(my $inherited_handle, ">&=9") and exit 76;' \
    '    print STDOUT "fd-closed\n" or exit 77;' \
    '    exit 0;' \
    '}' \
    'if ($mode eq "nonzero") {' \
    '    print STDOUT "must-not-escape\n";' \
    '    exit 44;' \
    '}' \
    'if ($mode eq "missing-lf") {' \
    '    print STDOUT "keychain-secret";' \
    '    exit 0;' \
    '}' \
    'if ($mode eq "nul") {' \
    '    print STDOUT "keychain\0secret\n";' \
    '    exit 0;' \
    '}' \
    'if ($mode eq "oversized") {' \
    '    print STDOUT(("A" x 65) . "\n");' \
    '    exit 0;' \
    '}' \
    'if ($mode eq "empty") {' \
    '    exit 0;' \
    '}' \
    'my $pid_file = shift @ARGV // exit 64;' \
    'open(my $pid_handle, ">", $pid_file) or exit 70;' \
    'print {$pid_handle} "$$\n" or exit 71;' \
    'close($pid_handle) or exit 72;' \
    'if ($mode eq "hang-term") {' \
    '    my $marker = shift @ARGV // exit 64;' \
    '    $SIG{TERM} = sub {' \
    '        open(my $marker_handle, ">", $marker) or exit 73;' \
    '        print {$marker_handle} "term\n" or exit 74;' \
    '        close($marker_handle) or exit 75;' \
    '        exit 0;' \
    '    };' \
    '} elsif ($mode eq "hang-ignore") {' \
    '    $SIG{TERM} = "IGNORE";' \
    '} elsif ($mode eq "close-output") {' \
    '    close(STDOUT);' \
    '} else {' \
    '    exit 64;' \
    '}' \
    'while (1) {' \
    '    select(undef, undef, undef, 1);' \
    '}' \
    > "$supervisor_fake"

supervisor_success_stdout="$logs_directory/supervisor-success.stdout"
supervisor_success_stderr="$logs_directory/supervisor-success.stderr"
supervisor_success_arguments="$logs_directory/supervisor-success.arguments"
/usr/bin/env -i /usr/bin/perl "$keychain_supervisor" \
    --timeout-seconds 2 \
    --term-grace-seconds 0.2 \
    --max-output-bytes 64 \
    -- \
    /usr/bin/perl "$supervisor_fake" \
    success "$supervisor_success_arguments" alpha "two words" \
    > "$supervisor_success_stdout" \
    2> "$supervisor_success_stderr" ||
    fail "the Keychain supervisor rejected valid output"
printf '%s\n' "keychain-secret" > "$test_root/expected"
/usr/bin/cmp -s "$test_root/expected" "$supervisor_success_stdout" ||
    fail "the Keychain supervisor changed valid output bytes"
printf '%s\n' alpha "two words" > "$test_root/expected"
/usr/bin/cmp -s "$test_root/expected" "$supervisor_success_arguments" ||
    fail "the Keychain supervisor changed child arguments"
assert_empty_file \
    "$supervisor_success_stderr" \
    "the Keychain supervisor wrote a success diagnostic"

supervisor_fd_stdout="$logs_directory/supervisor-fd.stdout"
supervisor_fd_stderr="$logs_directory/supervisor-fd.stderr"
/usr/bin/env -i /usr/bin/perl "$keychain_supervisor" \
    --timeout-seconds 2 \
    --term-grace-seconds 0.2 \
    --max-output-bytes 64 \
    -- \
    /usr/bin/perl "$supervisor_fake" fd-check \
    9> "$test_root/supervisor-inherited-fd" \
    > "$supervisor_fd_stdout" \
    2> "$supervisor_fd_stderr" ||
    fail "the Keychain supervisor did not close an inherited descriptor"
printf '%s\n' "fd-closed" > "$test_root/expected"
/usr/bin/cmp -s "$test_root/expected" "$supervisor_fd_stdout" ||
    fail "the Keychain supervisor descriptor test changed valid output"
assert_empty_file \
    "$supervisor_fd_stderr" \
    "the Keychain supervisor descriptor test wrote a diagnostic"

expect_supervisor_failure() {
    supervisor_case_name=$1
    supervisor_case_timeout=$2
    supervisor_case_grace=$3
    supervisor_case_maximum=$4
    shift 4
    supervisor_case_stdout="$logs_directory/$supervisor_case_name.stdout"
    supervisor_case_stderr="$logs_directory/$supervisor_case_name.stderr"

    set +e
    /usr/bin/env -i /usr/bin/perl "$keychain_supervisor" \
        --timeout-seconds "$supervisor_case_timeout" \
        --term-grace-seconds "$supervisor_case_grace" \
        --max-output-bytes "$supervisor_case_maximum" \
        -- \
        /usr/bin/perl "$supervisor_fake" "$@" \
        > "$supervisor_case_stdout" \
        2> "$supervisor_case_stderr"
    supervisor_case_status=$?
    set -e

    [ "$supervisor_case_status" -ne 0 ] ||
        fail "$supervisor_case_name unexpectedly succeeded"
    assert_empty_file \
        "$supervisor_case_stdout" \
        "$supervisor_case_name exposed rejected child output"
    assert_empty_file \
        "$supervisor_case_stderr" \
        "$supervisor_case_name wrote a failure diagnostic"
}

expect_supervisor_failure supervisor-child-failure 2 0.2 64 nonzero
expect_supervisor_failure supervisor-missing-lf 2 0.2 64 missing-lf
expect_supervisor_failure supervisor-nul 2 0.2 64 nul
expect_supervisor_failure supervisor-oversized 2 0.2 64 oversized
expect_supervisor_failure supervisor-empty 2 0.2 64 empty

supervisor_term_pid="$logs_directory/supervisor-term.pid"
supervisor_term_marker="$logs_directory/supervisor-term.marker"
expect_supervisor_failure \
    supervisor-term-timeout \
    1 \
    0.2 \
    64 \
    hang-term \
    "$supervisor_term_pid" \
    "$supervisor_term_marker"
[ -s "$supervisor_term_marker" ] ||
    fail "the Keychain supervisor did not send SIGTERM at its deadline"
supervisor_child_pid=$(/bin/cat "$supervisor_term_pid")
if /bin/kill -0 "$supervisor_child_pid" 2>/dev/null; then
    fail "the Keychain supervisor did not reap its SIGTERM child"
fi

supervisor_kill_pid="$logs_directory/supervisor-kill.pid"
expect_supervisor_failure \
    supervisor-kill-timeout \
    1 \
    0.2 \
    64 \
    hang-ignore \
    "$supervisor_kill_pid"
supervisor_child_pid=$(/bin/cat "$supervisor_kill_pid")
if /bin/kill -0 "$supervisor_child_pid" 2>/dev/null; then
    fail "the Keychain supervisor did not reap its SIGKILL child"
fi

supervisor_closed_output_pid="$logs_directory/supervisor-closed-output.pid"
expect_supervisor_failure \
    supervisor-closed-output-timeout \
    1 \
    0.2 \
    64 \
    close-output \
    "$supervisor_closed_output_pid"
supervisor_child_pid=$(/bin/cat "$supervisor_closed_output_pid")
if /bin/kill -0 "$supervisor_child_pid" 2>/dev/null; then
    fail "a child that closed stdout escaped the Keychain deadline"
fi

supervisor_interrupt_pid="$logs_directory/supervisor-interrupt-child.pid"
supervisor_interrupt_stdout="$logs_directory/supervisor-interrupt.stdout"
supervisor_interrupt_stderr="$logs_directory/supervisor-interrupt.stderr"
/usr/bin/env -i /usr/bin/perl "$keychain_supervisor" \
    --timeout-seconds 5 \
    --term-grace-seconds 0.2 \
    --max-output-bytes 64 \
    -- \
    /usr/bin/perl "$supervisor_fake" \
    hang-ignore "$supervisor_interrupt_pid" \
    > "$supervisor_interrupt_stdout" \
    2> "$supervisor_interrupt_stderr" &
supervisor_process_pid=$!
supervisor_wait_attempt=0
while [ ! -s "$supervisor_interrupt_pid" ] &&
    [ "$supervisor_wait_attempt" -lt 100 ]
do
    /usr/bin/perl -e 'select(undef, undef, undef, 0.01)'
    supervisor_wait_attempt=$((supervisor_wait_attempt + 1))
done
[ -s "$supervisor_interrupt_pid" ] ||
    fail "the Keychain supervisor interruption child did not start"
/bin/kill -TERM "$supervisor_process_pid"
set +e
wait "$supervisor_process_pid"
supervisor_interrupt_status=$?
set -e
[ "$supervisor_interrupt_status" -ne 0 ] ||
    fail "an interrupted Keychain supervisor unexpectedly succeeded"
assert_empty_file \
    "$supervisor_interrupt_stdout" \
    "an interrupted Keychain supervisor exposed child output"
assert_empty_file \
    "$supervisor_interrupt_stderr" \
    "an interrupted Keychain supervisor wrote a diagnostic"
supervisor_child_pid=$(/bin/cat "$supervisor_interrupt_pid")
if /bin/kill -0 "$supervisor_child_pid" 2>/dev/null; then
    fail "an interrupted Keychain supervisor did not reap its child"
fi

set +e
/usr/bin/env -i /usr/bin/perl "$keychain_supervisor" \
    --timeout-seconds 0 \
    --term-grace-seconds 0.2 \
    --max-output-bytes 64 \
    -- \
    /bin/true \
    > "$logs_directory/supervisor-invalid.stdout" \
    2> "$logs_directory/supervisor-invalid.stderr"
supervisor_invalid_status=$?
set -e
[ "$supervisor_invalid_status" -ne 0 ] ||
    fail "the Keychain supervisor accepted an invalid deadline"
assert_empty_file \
    "$logs_directory/supervisor-invalid.stdout" \
    "an invalid Keychain supervisor invocation wrote to stdout"
assert_empty_file \
    "$logs_directory/supervisor-invalid.stderr" \
    "an invalid Keychain supervisor invocation wrote to stderr"

identity_arguments="$logs_directory/keychain-identity.arguments"
(
    fail() {
        printf '%s\n' "$1" >&2
        exit 1
    }

    USER=stale-user
    HOME=/Users/stale-home
    export USER HOME
    . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
    alchemy_jwt_request_proof_key_run_id() {
        [ "$1" = "$keychain_supervisor" ] || return 1
        case "$2:$3${4:+:$4}" in
            32:-u)
                printf '%s\n' 501
                ;;
            257:-un)
                printf '%s\n' effective-user
                ;;
            4097:-P:effective-user)
                printf '%s\n' \
                    "effective-user:********:501:20::0:0:Effective User:/Users/effective home:/bin/zsh"
                ;;
            *)
                return 1
                ;;
        esac
    }
    alchemy_jwt_request_proof_key_run_keychain_supervisor() {
        printf '%s\n' "$@" > "$identity_arguments"
        printf '%s\n' "$valid_key"
    }

    load_login_keychain_secret \
        ALCHEMY_JWT_REQUEST_PROOF_KEY \
        "$keychain_supervisor"
    [ "$LOGIN_KEYCHAIN_SECRET_VALUE" = "$valid_key" ] ||
        fail "the effective-user Keychain lookup changed the password"
    [ "$USER" = stale-user ] && [ "$HOME" = /Users/stale-home ] ||
        fail "the effective-user Keychain lookup changed the caller environment"
) || fail "the effective-user Keychain lookup failed"
printf '%s\n' \
    "$keychain_supervisor" \
    --timeout-seconds \
    30 \
    --term-grace-seconds \
    2 \
    --max-output-bytes \
    44 \
    -- \
    /usr/bin/security \
    find-generic-password \
    -a \
    effective-user \
    -s \
    ALCHEMY_JWT_REQUEST_PROOF_KEY \
    -w \
    "/Users/effective home/Library/Keychains/login.keychain-db" \
    > "$test_root/expected"
/usr/bin/cmp -s "$test_root/expected" "$identity_arguments" ||
    fail "ambient USER or HOME changed the effective-user Keychain lookup"

for identity_case in uid-mismatch extra-field relative-home
do
    case "$identity_case" in
        uid-mismatch)
            identity_record="effective-user:********:502:20::0:0:Effective User:/Users/effective:/bin/zsh"
            ;;
        extra-field)
            identity_record="effective-user:********:501:20::0:0:Effective User:/Users/attacker:actual-home:/bin/zsh"
            ;;
        relative-home)
            identity_record="effective-user:********:501:20::0:0:Effective User:Users/effective:/bin/zsh"
            ;;
    esac
    identity_supervisor_called="$logs_directory/$identity_case.supervisor-called"
    set +e
    (
        fail() {
            printf '%s\n' "$1" >&2
            exit 1
        }

        . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
        alchemy_jwt_request_proof_key_run_id() {
            [ "$1" = "$keychain_supervisor" ] || return 1
            case "$2:$3${4:+:$4}" in
                32:-u)
                    printf '%s\n' 501
                    ;;
                257:-un)
                    printf '%s\n' effective-user
                    ;;
                4097:-P:effective-user)
                    printf '%s\n' "$identity_record"
                    ;;
                *)
                    return 1
                    ;;
            esac
        }
        alchemy_jwt_request_proof_key_run_keychain_supervisor() {
            printf '%s\n' called > "$identity_supervisor_called"
            printf '%s\n' "$valid_key"
        }
        load_login_keychain_secret \
            ALCHEMY_JWT_REQUEST_PROOF_KEY \
            "$keychain_supervisor"
    ) > "$logs_directory/$identity_case.stdout" \
        2> "$logs_directory/$identity_case.stderr"
    identity_status=$?
    set -e
    [ "$identity_status" -ne 0 ] ||
        fail "$identity_case account record unexpectedly succeeded"
    [ ! -e "$identity_supervisor_called" ] ||
        fail "$identity_case account record reached the Keychain supervisor"
    assert_empty_file \
        "$logs_directory/$identity_case.stdout" \
        "$identity_case account record wrote to stdout"
    [ -s "$logs_directory/$identity_case.stderr" ] ||
        fail "$identity_case account record did not report an error"
done

invoke_validator() {
    name=$1
    expected_result=$2
    key_value=$3
    last_stdout="$logs_directory/$name.stdout"
    last_stderr="$logs_directory/$name.stderr"

    set +e
    HOME="$test_root/no-login-keychain" \
        ALCHEMY_JWT_REQUEST_PROOF_KEY="$key_value" \
        "$validator" > "$last_stdout" 2> "$last_stderr"
    status=$?
    set -e

    case "$expected_result" in
        success)
            [ "$status" -eq 0 ] || fail "$name unexpectedly failed"
            assert_empty_file "$last_stdout" "$name wrote to stdout"
            assert_empty_file "$last_stderr" "$name wrote to stderr"
            ;;
        failure)
            [ "$status" -ne 0 ] || fail "$name unexpectedly succeeded"
            assert_empty_file "$last_stdout" "$name wrote to stdout"
            [ -s "$last_stderr" ] || fail "$name did not report an error"
            ;;
        *)
            fail "invalid expected result for $name"
            ;;
    esac
}

invoke_traced_validator() {
    name=$1
    key_value=$2
    shift 2
    last_stdout="$logs_directory/$name.stdout"
    last_stderr="$logs_directory/$name.stderr"

    set +e
    HOME="$test_root/no-login-keychain" \
        ALCHEMY_JWT_REQUEST_PROOF_KEY="$key_value" \
        "$@" "$validator" > "$last_stdout" 2> "$last_stderr"
    traced_status=$?
    set -e

    [ "$traced_status" -eq 0 ] ||
        fail "$name unexpectedly failed"
    assert_empty_file "$last_stdout" "$name wrote to stdout"
    /usr/bin/grep -F "set +x" "$last_stderr" >/dev/null 2>&1 ||
        fail "$name did not enable tracing before the loader disabled it"
    if /usr/bin/grep -F "$valid_key" \
        "$last_stdout" "$last_stderr" >/dev/null 2>&1
    then
        fail "$name exposed the request-proof key"
    fi
}

invoke_bundler() {
    name=$1
    expected_result=$2
    configuration=$3
    target_build_dir=$4
    resources_path=$5
    output_path=$6
    key_value=$7
    last_stdout="$logs_directory/$name.stdout"
    last_stderr="$logs_directory/$name.stderr"

    set +e
    CONFIGURATION="$configuration" \
        TARGET_BUILD_DIR="$target_build_dir" \
        UNLOCALIZED_RESOURCES_FOLDER_PATH="$resources_path" \
        SCRIPT_OUTPUT_FILE_COUNT=1 \
        SCRIPT_OUTPUT_FILE_0="$output_path" \
        HOME="$test_root/no-login-keychain" \
        ALCHEMY_JWT_REQUEST_PROOF_KEY="$key_value" \
        "$bundler" > "$last_stdout" 2> "$last_stderr"
    status=$?
    set -e

    case "$expected_result" in
        success)
            [ "$status" -eq 0 ] || fail "$name unexpectedly failed"
            assert_empty_file "$last_stdout" "$name wrote to stdout"
            assert_empty_file "$last_stderr" "$name wrote to stderr"
            ;;
        failure)
            [ "$status" -ne 0 ] || fail "$name unexpectedly succeeded"
            assert_empty_file "$last_stdout" "$name wrote to stdout"
            [ -s "$last_stderr" ] || fail "$name did not report an error"
            ;;
        *)
            fail "invalid expected result for $name"
            ;;
    esac
}

invoke_artifact_validator() {
    name=$1
    expected_result=$2
    platform=$3
    artifact=$4
    key_value=$5
    last_stdout="$logs_directory/$name.stdout"
    last_stderr="$logs_directory/$name.stderr"

    set +e
    HOME="$test_root/no-login-keychain" \
        ALCHEMY_JWT_REQUEST_PROOF_KEY="$key_value" \
        "$artifact_validator" "$platform" "$artifact" \
        > "$last_stdout" 2> "$last_stderr"
    status=$?
    set -e

    case "$expected_result" in
        success)
            [ "$status" -eq 0 ] || fail "$name unexpectedly failed"
            assert_empty_file "$last_stdout" "$name wrote to stdout"
            assert_empty_file "$last_stderr" "$name wrote to stderr"
            ;;
        failure)
            [ "$status" -ne 0 ] || fail "$name unexpectedly succeeded"
            assert_empty_file "$last_stdout" "$name wrote to stdout"
            [ -s "$last_stderr" ] || fail "$name did not report an error"
            ;;
        *)
            fail "invalid expected result for $name"
            ;;
    esac
}

write_macos_entitlements() {
    wme_bundle=$1
    wme_identifier=$2
    wme_role=$3
    wme_plist="$wme_bundle/Contents/SignedEntitlements.plist"
    /usr/bin/plutil -create xml1 "$wme_plist"
    /usr/libexec/PlistBuddy \
        -c "Add :com.apple.application-identifier string TESTTEAM.$wme_identifier" \
        -c "Add :com.apple.developer.team-identifier string TESTTEAM" \
        -c "Add :com.apple.security.app-sandbox bool true" \
        -c "Add :com.apple.security.network.client bool true" \
        -c "Add :com.apple.security.application-groups array" \
        -c "Add :com.apple.security.application-groups:0 string TESTTEAM.group.org.lil.wallet" \
        -c "Add :keychain-access-groups array" \
        "$wme_plist"
    case "$wme_role" in
        cloudkit)
            /usr/libexec/PlistBuddy \
                -c "Add :keychain-access-groups:0 string TESTTEAM.org.lil.keychain" \
                -c "Add :keychain-access-groups:1 string TESTTEAM.org.lil.wallet.rpc-auth" \
                -c "Add :com.apple.developer.icloud-container-identifiers array" \
                -c "Add :com.apple.developer.icloud-container-identifiers:0 string iCloud.org.lil.wallet" \
                -c "Add :com.apple.developer.icloud-services array" \
                -c "Add :com.apple.developer.icloud-services:0 string CloudKit" \
                "$wme_plist"
            ;;
        safari)
            /usr/libexec/PlistBuddy \
                -c "Add :keychain-access-groups:0 string TESTTEAM.org.lil.wallet.rpc-auth" \
                -c "Add :com.apple.security.temporary-exception.apple-events array" \
                -c "Add :com.apple.security.temporary-exception.apple-events:0 string org.lil.wallet.ambient" \
                "$wme_plist"
            ;;
        *) fail "invalid macOS entitlement fixture role $wme_role" ;;
    esac
}

write_mobile_entitlements() {
    wmobile_bundle=$1
    wmobile_identifier=$2
    wmobile_role=$3
    wmobile_plist="$wmobile_bundle/SignedEntitlements.plist"
    /usr/bin/plutil -create xml1 "$wmobile_plist"
    /usr/libexec/PlistBuddy \
        -c "Add :application-identifier string TESTTEAM.$wmobile_identifier" \
        -c "Add :com.apple.developer.team-identifier string TESTTEAM" \
        -c "Add :com.apple.security.application-groups array" \
        -c "Add :com.apple.security.application-groups:0 string group.org.lil.wallet" \
        -c "Add :keychain-access-groups array" \
        "$wmobile_plist"
    case "$wmobile_role" in
        app)
            /usr/libexec/PlistBuddy \
                -c "Add :keychain-access-groups:0 string TESTTEAM.org.lil.keychain" \
                -c "Add :keychain-access-groups:1 string TESTTEAM.org.lil.wallet.safari-approval" \
                -c "Add :keychain-access-groups:2 string TESTTEAM.org.lil.wallet.rpc-auth" \
                "$wmobile_plist"
            ;;
        safari)
            /usr/libexec/PlistBuddy \
                -c "Add :keychain-access-groups:0 string TESTTEAM.org.lil.wallet.safari-approval" \
                -c "Add :keychain-access-groups:1 string TESTTEAM.org.lil.wallet.rpc-auth" \
                "$wmobile_plist"
            ;;
        *)
            fail "unknown mobile entitlement fixture role"
            ;;
    esac
    printf '%s\n' TESTTEAM > "$wmobile_bundle/SigningTeam"
}

reorder_mobile_keychain_groups() {
    rmk_app=$1
    rmk_extension_name=$2
    /usr/libexec/PlistBuddy \
        -c "Set :keychain-access-groups:0 TESTTEAM.org.lil.wallet.rpc-auth" \
        -c "Set :keychain-access-groups:2 TESTTEAM.org.lil.keychain" \
        "$rmk_app/SignedEntitlements.plist"
    /usr/libexec/PlistBuddy \
        -c "Set :keychain-access-groups:0 TESTTEAM.org.lil.wallet.rpc-auth" \
        -c "Set :keychain-access-groups:1 TESTTEAM.org.lil.wallet.safari-approval" \
        "$rmk_app/PlugIns/$rmk_extension_name/SignedEntitlements.plist"
}

for executable in "$validator" "$bundler" "$artifact_validator"; do
    [ -x "$executable" ] || fail "$executable is not executable"
done

invoke_validator valid-environment-key success "$valid_key"
invoke_traced_validator \
    explicit-xtrace-does-not-leak \
    "$valid_key" \
    /bin/sh -x
invoke_traced_validator \
    inherited-xtrace-does-not-leak \
    "$valid_key" \
    /usr/bin/env SHELLOPTS=xtrace /bin/sh

invoke_validator newline-key failure "${valid_key}
"
invoke_validator bom-key failure "﻿${valid_key}"
crlf_key_with_sentinel=$(printf '%s\r\n.' "$valid_key")
crlf_key=${crlf_key_with_sentinel%?}
invoke_validator crlf-key failure "$crlf_key"
unset crlf_key crlf_key_with_sentinel
invoke_validator invalid-character failure \
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA*"
invoke_validator noncanonical-base64url failure \
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB"
invoke_validator missing-environment-and-keychain failure ""

printf '%s\n' "$other_fingerprint" \
    > "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
invoke_validator wrong-fingerprint failure "$valid_key"
printf '%s\n' "$valid_fingerprint" \
    > "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"

printf '%s\r\n' "$valid_fingerprint" \
    > "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
invoke_validator malformed-fingerprint failure "$valid_key"
printf '%s\n' "$valid_fingerprint" \
    > "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"

/bin/mv \
    "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256" \
    "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256.saved"
invoke_validator missing-fingerprint failure "$valid_key"
/bin/mv \
    "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256.saved" \
    "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"

invoke_validator valid-but-unpinned-replacement failure "$other_key"

(
    fail() {
        exit 1
    }

    ALCHEMY_JWT_REQUEST_PROOF_KEY=$other_key
    export ALCHEMY_JWT_REQUEST_PROOF_KEY
    . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
    ALCHEMY_JWT_REQUEST_PROOF_KEY=$valid_key
    load_alchemy_jwt_request_proof_key \
        "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
    [ "$ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE" = "$valid_key" ] ||
        fail "a post-source request-proof assignment did not take precedence"
) || fail "post-source request-proof precedence failed"

(
    fail() {
        exit 1
    }

    . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
    ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE=$other_key
    ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT=bad
    export ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE \
        ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT
    ALCHEMY_JWT_REQUEST_PROOF_KEY=$valid_key
    load_alchemy_jwt_request_proof_key \
        "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
    [ "$ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE" = "$valid_key" ] ||
        fail "an unvalidated private cache overrode a post-source public assignment"
) || fail "unvalidated request-proof cache precedence failed"

for post_source_value in "" too-short
do
    case "$post_source_value" in
        "")
            post_source_expected_error="is unavailable in the environment and login Keychain"
            ;;
        *)
            post_source_expected_error="must contain exactly 43 characters"
            ;;
    esac
    set +e
    (
        fail() {
            printf '%s\n' "$1" >&2
            exit 1
        }

        HOME="$test_root/no-login-keychain"
        ALCHEMY_JWT_REQUEST_PROOF_KEY=$valid_key
        export HOME ALCHEMY_JWT_REQUEST_PROOF_KEY
        . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
        ALCHEMY_JWT_REQUEST_PROOF_KEY=$post_source_value
        load_alchemy_jwt_request_proof_key \
            "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
    ) > "$logs_directory/post-source-selection.stdout" \
        2> "$logs_directory/post-source-selection.stderr"
    post_source_selection_status=$?
    set -e
    [ "$post_source_selection_status" -ne 0 ] ||
        fail "an empty or malformed post-source assignment fell back to the captured key"
    /usr/bin/grep -F "$post_source_expected_error" \
        "$logs_directory/post-source-selection.stderr" >/dev/null ||
        fail "post-source selection did not fail through the selected credential source"
done
unset post_source_value \
    post_source_expected_error \
    post_source_selection_status

set +e
(
    fail() {
        printf '%s\n' "$1" >&2
        exit 1
    }

    . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
    ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE=too-short
    ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT=bad
    _alchemy_jwt_request_proof_key_cache_valid=1
    export ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE \
        ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT \
        _alchemy_jwt_request_proof_key_cache_valid
    load_alchemy_jwt_request_proof_key \
        "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
) >"$logs_directory/post-source-cache.stdout" \
    2>"$logs_directory/post-source-cache.stderr"
post_source_cache_status=$?
set -e
[ "$post_source_cache_status" -ne 0 ] ||
    fail "a hostile post-source request-proof cache bypassed validation"
/usr/bin/grep -F "must contain exactly 43 characters" \
    "$logs_directory/post-source-cache.stderr" >/dev/null ||
    fail "a hostile post-source request-proof cache did not fail validation"
unset post_source_cache_status

preload_export_probe="$logs_directory/hostile-preload-export-environment.txt"
export_probe="$logs_directory/hostile-export-environment.txt"
hostile_trace_probe="$logs_directory/hostile-export-xtrace.txt"
(
    fail() {
        exit 1
    }
    ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE=preexisting
    ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT=preexisting
    _alchemy_jwt_request_proof_key_cache_valid=preexisting
    ALCHEMY_JWT_REQUEST_PROOF_KEY=$valid_key
    _alchemy_jwt_request_proof_key_captured_environment_value=preexisting
    LOGIN_KEYCHAIN_SECRET_VALUE=preexisting
    login_keychain_output_with_sentinel=preexisting
    login_keychain_output=preexisting
    alchemy_key_snapshot=preexisting
    alchemy_key_public_assignment_present=preexisting
    alchemy_key_prefix=preexisting
    alchemy_final_character=preexisting
    resource_with_sentinel=preexisting
    bundled_key=preexisting
    export ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE \
        ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT \
        _alchemy_jwt_request_proof_key_cache_valid \
        ALCHEMY_JWT_REQUEST_PROOF_KEY \
        _alchemy_jwt_request_proof_key_captured_environment_value \
        LOGIN_KEYCHAIN_SECRET_VALUE \
        login_keychain_output_with_sentinel \
        login_keychain_output \
        alchemy_key_snapshot \
        alchemy_key_public_assignment_present \
        alchemy_key_prefix \
        alchemy_final_character \
        resource_with_sentinel \
        bundled_key
    unset LC_ALL
    set -a
    set -x
    . "$fixture_scripts_directory/alchemy_jwt_request_proof_key_common.sh"
    [ "${ALCHEMY_JWT_REQUEST_PROOF_KEY+x}" != x ] ||
        fail "the source request-proof key remained public"
    [ "${ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE+x}" != x ] ||
        fail "a hostile request-proof cache survived source bootstrap"
    [ "${LOGIN_KEYCHAIN_SECRET_VALUE+x}" != x ] ||
        fail "a hostile Keychain cache survived source bootstrap"
    /usr/bin/env > "$preload_export_probe"
    load_alchemy_jwt_request_proof_key \
        "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
    [ "${LC_ALL+x}" != x ] ||
        fail "the request-proof loader changed the caller locale"

    cached_request_proof_key=$ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE
    export ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE \
        ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT
    ALCHEMY_JWT_REQUEST_PROOF_KEY=$other_key
    export ALCHEMY_JWT_REQUEST_PROOF_KEY
    load_alchemy_jwt_request_proof_key \
        "$fixture_scripts_directory/alchemy_jwt_request_proof_key.sha256"
    [ "$ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE" = "$cached_request_proof_key" ] ||
        fail "a cached request-proof key was unexpectedly replaced"
    [ "${ALCHEMY_JWT_REQUEST_PROOF_KEY+x}" != x ] ||
        fail "a cached request-proof reload did not scrub the public key"
    unset cached_request_proof_key
    /usr/bin/env > "$export_probe"
) 2> "$hostile_trace_probe"
if /usr/bin/grep -F "$valid_key" \
    "$preload_export_probe" "$export_probe" "$hostile_trace_probe" \
    >/dev/null 2>&1
then
    fail "the request-proof key was inherited by a child process"
fi
if /usr/bin/grep -F "$other_key" "$hostile_trace_probe" >/dev/null 2>&1; then
    fail "a cached request-proof reload exposed its public assignment through xtrace"
fi
for key_variable in \
    ALCHEMY_JWT_REQUEST_PROOF_KEY_VALUE \
    ALCHEMY_JWT_REQUEST_PROOF_KEY_FINGERPRINT \
    _alchemy_jwt_request_proof_key_cache_valid \
    ALCHEMY_JWT_REQUEST_PROOF_KEY \
    _alchemy_jwt_request_proof_key_captured_environment_value \
    LOGIN_KEYCHAIN_SECRET_VALUE \
    login_keychain_output_with_sentinel \
    login_keychain_output \
    alchemy_key_snapshot \
    alchemy_key_public_assignment_present \
    alchemy_key_prefix \
    alchemy_final_character \
    resource_with_sentinel \
    bundled_key
do
    if /usr/bin/grep -E "^${key_variable}=" \
        "$preload_export_probe" "$export_probe" >/dev/null 2>&1
    then
        fail "$key_variable retained an inherited export attribute"
    fi
done

valid_key_file=$valid_key
newline_key_file=$valid_key
wrong_mode_key=invalid
replacement_key_file=$other_key

target_build_dir="$test_root/build products with spaces"
resources_path="Big Wallet.app/Resources"
resource_directory="$target_build_dir/$resources_path"
resource_path="$resource_directory/AlchemyJWTRequestProofKey"
/bin/mkdir -p "$resource_directory"

invoke_bundler \
    release-bundle \
    success \
    Release \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    "$newline_key_file"
assert_file_contents \
    "$valid_key" \
    "$resource_path" \
    "the bundled key was not normalized to 43 bytes"
[ "$(/usr/bin/stat -f '%Lp' -- "$resource_path")" = "644" ] ||
    fail "the bundled request-proof resource is not mode 0644"

invoke_bundler \
    debug-bundle \
    success \
    Debug \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    "$valid_key_file"
assert_file_contents \
    "$valid_key" \
    "$resource_path" \
    "a Debug build did not bundle the required request-proof key"

printf '%s' "$valid_key" > "$resource_path"
invoke_bundler \
    debug-without-key-fails-and-removes-stale-resource \
    failure \
    Debug \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    ""
[ ! -e "$resource_path" ] ||
    fail "a Debug build retained a stale request-proof resource"

invoke_bundler \
    debug-without-key-fails-with-clean-output \
    failure \
    Debug \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    ""

printf '%s' "$valid_key" > "$resource_path"
invoke_bundler \
    release-without-key-fails-and-removes-stale-resource \
    failure \
    Release \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    ""
[ ! -e "$resource_path" ] ||
    fail "a missing-key Release build retained a stale resource"

printf '%s' "preserve-existing-resource" > "$resource_path"
invoke_bundler \
    invalid-release-key-removes-stale-output \
    failure \
    Release \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    "$wrong_mode_key"
[ ! -e "$resource_path" ] ||
    fail "an invalid Release key left a stale request-proof resource"

printf '%s' "preserve-existing-resource" > "$resource_path"
invoke_bundler \
    unpinned-debug-key-removes-stale-output \
    failure \
    Debug \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    "$replacement_key_file"
[ ! -e "$resource_path" ] ||
    fail "an unpinned Debug key left a stale request-proof resource"

invoke_bundler \
    mismatched-output-path \
    failure \
    Release \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_directory/not-the-resource" \
    "$valid_key_file"

leaf_symlink_target="$test_root/leaf symlink target"
/bin/mkdir -p "$leaf_symlink_target"
/bin/ln -s "$leaf_symlink_target" "$resource_path"
invoke_bundler \
    leaf-symlink-is-safely-replaced \
    success \
    Release \
    "$target_build_dir" \
    "$resources_path" \
    "$resource_path" \
    "$valid_key_file"
[ ! -L "$resource_path" ] && [ -f "$resource_path" ] ||
    fail "the bundler did not replace a stale leaf symlink with a regular file"
assert_file_contents \
    "$valid_key" \
    "$resource_path" \
    "the replacement for a stale leaf symlink did not contain the pinned key"
leaf_symlink_entries=$(
    /usr/bin/find -P "$leaf_symlink_target" -mindepth 1 -print
) || fail "the leaf symlink target could not be inspected"
[ -z "$leaf_symlink_entries" ] ||
    fail "the bundler wrote through a leaf symlink"
/bin/rm -f "$resource_path"

parent_symlink_build="$test_root/parent symlink build"
parent_symlink_target="$test_root/parent symlink target"
/bin/mkdir -p "$parent_symlink_build/Big Wallet.app" "$parent_symlink_target"
/bin/ln -s "$parent_symlink_target" \
    "$parent_symlink_build/Big Wallet.app/Resources"
invoke_bundler \
    parent-symlink-fails-closed \
    failure \
    Release \
    "$parent_symlink_build" \
    "Big Wallet.app/Resources" \
    "$parent_symlink_build/Big Wallet.app/Resources/AlchemyJWTRequestProofKey" \
    "$valid_key_file"

ios_artifact="$test_root/iOS release artifact"
ios_app="$ios_artifact/Products/Applications/Big Wallet.app"
ios_extension="$ios_app/PlugIns/Safari iOS.appex"
/bin/mkdir -p "$ios_extension"
write_mobile_entitlements "$ios_app" org.lil.wallet app
write_mobile_entitlements "$ios_extension" org.lil.wallet.Safari safari
printf '%s' "$valid_key" > "$ios_app/AlchemyJWTRequestProofKey"
printf '%s' "$valid_key" > "$ios_extension/AlchemyJWTRequestProofKey"
/bin/chmod 0644 \
    "$ios_app/AlchemyJWTRequestProofKey" \
    "$ios_extension/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    ios-directory \
    success \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"

ios_missing_app_group="$test_root/iOS extension missing shared App Group"
/usr/bin/ditto "$ios_artifact" "$ios_missing_app_group"
/usr/libexec/PlistBuddy -c "Delete :com.apple.security.application-groups" \
    "$ios_missing_app_group/Products/Applications/Big Wallet.app/PlugIns/Safari iOS.appex/SignedEntitlements.plist"
invoke_artifact_validator ios-extension-missing-app-group failure IOS "$ios_missing_app_group" "$valid_key_file"

ios_reordered_artifact="$test_root/iOS reordered keychain groups"
/usr/bin/ditto "$ios_artifact" "$ios_reordered_artifact"
reorder_mobile_keychain_groups \
    "$ios_reordered_artifact/Products/Applications/Big Wallet.app" \
    "Safari iOS.appex"
invoke_artifact_validator \
    ios-reordered-keychain-groups success IOS \
    "$ios_reordered_artifact" "$valid_key_file"

for malformed_entitlement in missing scalar dictionary non-string duplicate newline; do
    malformed_artifact="$test_root/iOS $malformed_entitlement keychain groups"
    /usr/bin/ditto "$ios_artifact" "$malformed_artifact"
    malformed_plist="$malformed_artifact/Products/Applications/Big Wallet.app/PlugIns/Safari iOS.appex/SignedEntitlements.plist"
    case "$malformed_entitlement" in
        missing)
            /usr/bin/plutil -remove keychain-access-groups "$malformed_plist"
            ;;
        scalar)
            /usr/bin/plutil -replace keychain-access-groups \
                -string TESTTEAM.org.lil.wallet.safari-approval "$malformed_plist"
            ;;
        dictionary)
            /usr/bin/plutil -replace keychain-access-groups \
                -json '{"0":"TESTTEAM.org.lil.wallet.safari-approval","1":"TESTTEAM.org.lil.wallet.rpc-auth"}' \
                "$malformed_plist"
            ;;
        non-string)
            /usr/bin/plutil -replace keychain-access-groups.1 -integer 1 \
                "$malformed_plist"
            ;;
        duplicate)
            /usr/bin/plutil -replace keychain-access-groups.1 \
                -string TESTTEAM.org.lil.wallet.safari-approval "$malformed_plist"
            ;;
        newline)
            /usr/bin/plutil -replace keychain-access-groups.1 \
                -string 'TESTTEAM.org.lil.wallet.rpc-auth
' "$malformed_plist"
            ;;
    esac
    invoke_artifact_validator \
        "ios-$malformed_entitlement-keychain-groups" failure IOS \
        "$malformed_artifact" "$valid_key_file"
done

ios_source_keychain_artifact="$test_root/iOS extension source keychain group"
/usr/bin/ditto "$ios_artifact" "$ios_source_keychain_artifact"
/usr/libexec/PlistBuddy \
    -c "Add :keychain-access-groups:2 string TESTTEAM.org.lil.keychain" \
    "$ios_source_keychain_artifact/Products/Applications/Big Wallet.app/PlugIns/Safari iOS.appex/SignedEntitlements.plist"
invoke_artifact_validator \
    ios-extension-source-keychain-group failure IOS \
    "$ios_source_keychain_artifact" "$valid_key_file"

ios_missing_approval_artifact="$test_root/iOS extension missing approval group"
/usr/bin/ditto "$ios_artifact" "$ios_missing_approval_artifact"
/usr/libexec/PlistBuddy \
    -c "Delete :keychain-access-groups:0" \
    "$ios_missing_approval_artifact/Products/Applications/Big Wallet.app/PlugIns/Safari iOS.appex/SignedEntitlements.plist"
invoke_artifact_validator \
    ios-extension-missing-approval-group failure IOS \
    "$ios_missing_approval_artifact" "$valid_key_file"

ios_missing_rpc_artifact="$test_root/iOS extension missing RPC group"
/usr/bin/ditto "$ios_artifact" "$ios_missing_rpc_artifact"
/usr/libexec/PlistBuddy \
    -c "Delete :keychain-access-groups:1" \
    "$ios_missing_rpc_artifact/Products/Applications/Big Wallet.app/PlugIns/Safari iOS.appex/SignedEntitlements.plist"
invoke_artifact_validator \
    ios-extension-missing-rpc-group failure IOS \
    "$ios_missing_rpc_artifact" "$valid_key_file"

ios_extra_group_artifact="$test_root/iOS extension extra keychain group"
/usr/bin/ditto "$ios_artifact" "$ios_extra_group_artifact"
/usr/libexec/PlistBuddy \
    -c "Add :keychain-access-groups:2 string TESTTEAM.org.lil.wallet.unexpected" \
    "$ios_extra_group_artifact/Products/Applications/Big Wallet.app/PlugIns/Safari iOS.appex/SignedEntitlements.plist"
invoke_artifact_validator \
    ios-extension-extra-keychain-group failure IOS \
    "$ios_extra_group_artifact" "$valid_key_file"

ios_host_missing_source_artifact="$test_root/iOS host missing source keychain group"
/usr/bin/ditto "$ios_artifact" "$ios_host_missing_source_artifact"
/usr/libexec/PlistBuddy \
    -c "Delete :keychain-access-groups:0" \
    "$ios_host_missing_source_artifact/Products/Applications/Big Wallet.app/SignedEntitlements.plist"
invoke_artifact_validator \
    ios-host-missing-source-keychain-group failure IOS \
    "$ios_host_missing_source_artifact" "$valid_key_file"

/bin/chmod 0600 "$ios_extension/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    rejects-unsafe-resource-mode \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
/bin/chmod 0644 "$ios_extension/AlchemyJWTRequestProofKey"

ios_extension_decoy="$test_root/iOS extension decoy"
/bin/mv "$ios_extension" "$ios_extension_decoy"
/bin/ln -s "$ios_extension_decoy" "$ios_extension"
invoke_artifact_validator \
    rejects-symlinked-required-ancestor-with-decoy \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
/bin/rm -f "$ios_extension"
/bin/mv "$ios_extension_decoy" "$ios_extension"

unreadable_subtree="$ios_artifact/unreadable subtree"
/bin/mkdir -p "$unreadable_subtree"
printf '%s' "$valid_key" \
    > "$unreadable_subtree/AlchemyJWTRequestProofKey"
/bin/chmod 0000 "$unreadable_subtree"
invoke_artifact_validator \
    rejects-find-permission-failure \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
/bin/chmod 0700 "$unreadable_subtree"
/bin/rm -rf "$unreadable_subtree"

printf '%s' "$valid_key" \
    > "$ios_app/.AlchemyJWTRequestProofKey.interrupted"
invoke_artifact_validator \
    rejects-temporary-resource \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
/bin/rm -f "$ios_app/.AlchemyJWTRequestProofKey.interrupted"

decoy_bundle="$ios_app/Frameworks/Decoy.framework"
/bin/mkdir -p "$decoy_bundle"
printf '%s' "$valid_key" > "$decoy_bundle/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    rejects-decoy-resource \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
/bin/rm -rf "$ios_app/Frameworks"

test_bundle="$ios_app/PlugIns/Tests iOS.xctest"
/bin/mkdir -p "$test_bundle"
printf '%s' "$valid_key" > "$test_bundle/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    rejects-test-bundle-resource \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
/bin/rm -rf "$test_bundle"

printf '%s' "$other_key" > "$ios_extension/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    rejects-mismatched-extension \
    failure \
    IOS \
    "$ios_artifact" \
    "$valid_key_file"
printf '%s' "$valid_key" > "$ios_extension/AlchemyJWTRequestProofKey"

ios_ipa_source="$test_root/iOS IPA source"
ios_ipa="$test_root/iOS release.ipa"
/bin/mkdir -p "$ios_ipa_source/Payload"
/usr/bin/ditto "$ios_app" \
    "$ios_ipa_source/Payload/Big Wallet.app"
/usr/bin/ditto -c -k "$ios_ipa_source" "$ios_ipa"
invoke_artifact_validator ios-ipa success IOS "$ios_ipa" "$valid_key_file"

decoy_ipa_source="$test_root/iOS decoy IPA source"
decoy_ipa="$test_root/iOS decoy release.ipa"
/bin/mkdir -p \
    "$decoy_ipa_source/Payload/Big Wallet.app" \
    "$decoy_ipa_source/Decoy"
/usr/bin/ditto "$ios_app" \
    "$decoy_ipa_source/Decoy/Big Wallet.app"
/usr/bin/ditto -c -k "$decoy_ipa_source" "$decoy_ipa"
invoke_artifact_validator \
    rejects-complete-decoy-app-outside-fixed-ipa-root \
    failure \
    IOS \
    "$decoy_ipa" \
    "$valid_key_file"

vision_artifact="$test_root/visionOS release artifact"
vision_app="$vision_artifact/Products/Applications/Big Wallet.app"
vision_extension="$vision_app/PlugIns/Safari visionOS.appex"
/bin/mkdir -p "$vision_extension"
write_mobile_entitlements "$vision_app" org.lil.wallet app
write_mobile_entitlements "$vision_extension" org.lil.wallet.Safari safari
printf '%s' "$valid_key" > "$vision_app/AlchemyJWTRequestProofKey"
printf '%s' "$valid_key" > "$vision_extension/AlchemyJWTRequestProofKey"
/bin/chmod 0644 \
    "$vision_app/AlchemyJWTRequestProofKey" \
    "$vision_extension/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    visionos-directory \
    success \
    VISION_OS \
    "$vision_artifact" \
    "$valid_key_file"

vision_reordered_artifact="$test_root/visionOS reordered keychain groups"
/usr/bin/ditto "$vision_artifact" "$vision_reordered_artifact"
reorder_mobile_keychain_groups \
    "$vision_reordered_artifact/Products/Applications/Big Wallet.app" \
    "Safari visionOS.appex"
invoke_artifact_validator \
    visionos-reordered-keychain-groups success VISION_OS \
    "$vision_reordered_artifact" "$valid_key_file"

vision_source_keychain_artifact="$test_root/visionOS extension source keychain group"
/usr/bin/ditto "$vision_artifact" "$vision_source_keychain_artifact"
/usr/libexec/PlistBuddy \
    -c "Add :keychain-access-groups:2 string TESTTEAM.org.lil.keychain" \
    "$vision_source_keychain_artifact/Products/Applications/Big Wallet.app/PlugIns/Safari visionOS.appex/SignedEntitlements.plist"
invoke_artifact_validator \
    visionos-extension-source-keychain-group failure VISION_OS \
    "$vision_source_keychain_artifact" "$valid_key_file"

vision_host_missing_approval_artifact="$test_root/visionOS host missing approval group"
/usr/bin/ditto "$vision_artifact" "$vision_host_missing_approval_artifact"
/usr/libexec/PlistBuddy \
    -c "Delete :keychain-access-groups:1" \
    "$vision_host_missing_approval_artifact/Products/Applications/Big Wallet.app/SignedEntitlements.plist"
invoke_artifact_validator \
    visionos-host-missing-approval-group failure VISION_OS \
    "$vision_host_missing_approval_artifact" "$valid_key_file"

vision_wrong_app_group="$test_root/visionOS host with different App Group"
/usr/bin/ditto "$vision_artifact" "$vision_wrong_app_group"
/usr/libexec/PlistBuddy -c "Set :com.apple.security.application-groups:0 group.org.lil.wrong" \
    "$vision_wrong_app_group/Products/Applications/Big Wallet.app/SignedEntitlements.plist"
invoke_artifact_validator visionos-host-wrong-app-group failure VISION_OS "$vision_wrong_app_group" "$valid_key_file"

mac_artifact="$test_root/macOS release artifact"
mac_app="$mac_artifact/Products/Applications/Big Wallet.app"
mac_extension="$mac_app/Contents/PlugIns/Safari macOS.appex"
ambient_app="$mac_app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app"
/bin/mkdir -p \
    "$mac_app/Contents/Resources" \
    "$mac_app/Contents/MacOS" \
    "$mac_extension/Contents/Resources" \
    "$ambient_app/Contents/Resources" \
    "$ambient_app/Contents/MacOS"
/bin/cp \
    "$repository_directory/App macOS/Info.plist" \
    "$mac_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string org.lil.wallet \
    "$mac_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleExecutable -string "Big Wallet" \
    "$mac_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundlePackageType -string APPL \
    "$mac_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string 1.0.99 \
    "$mac_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string 148 \
    "$mac_app/Contents/Info.plist"
/bin/cp \
    "$repository_directory/Big Wallet Ambient/Info.plist" \
    "$ambient_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string org.lil.wallet.ambient \
    "$ambient_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleExecutable -string "Big Wallet" \
    "$ambient_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundlePackageType -string APPL \
    "$ambient_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string 1.0.99 \
    "$ambient_app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string 148 \
    "$ambient_app/Contents/Info.plist"
/bin/cp \
    "$repository_directory/Safari macOS/Info.plist" \
    "$mac_extension/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string org.lil.wallet.Safari \
    "$mac_extension/Contents/Info.plist"
/bin/cp /usr/bin/true "$mac_app/Contents/MacOS/Big Wallet"
/bin/cp /usr/bin/true "$ambient_app/Contents/MacOS/Big Wallet"
/bin/chmod 0755 \
    "$mac_app/Contents/MacOS/Big Wallet" \
    "$ambient_app/Contents/MacOS/Big Wallet"
printf '%s\n' TESTTEAM > "$mac_app/Contents/SigningTeam"
printf '%s\n' TESTTEAM > "$ambient_app/Contents/SigningTeam"
printf '%s\n' TESTTEAM > "$mac_extension/Contents/SigningTeam"
write_macos_entitlements "$mac_app" org.lil.wallet cloudkit
write_macos_entitlements "$ambient_app" org.lil.wallet.ambient cloudkit
write_macos_entitlements "$mac_extension" org.lil.wallet.Safari safari
printf '%s' "$valid_key" \
    > "$mac_app/Contents/Resources/AlchemyJWTRequestProofKey"
printf '%s' "$valid_key" \
    > "$mac_extension/Contents/Resources/AlchemyJWTRequestProofKey"
printf '%s' "$valid_key" \
    > "$ambient_app/Contents/Resources/AlchemyJWTRequestProofKey"
/bin/chmod 0644 \
    "$mac_app/Contents/Resources/AlchemyJWTRequestProofKey" \
    "$mac_extension/Contents/Resources/AlchemyJWTRequestProofKey" \
    "$ambient_app/Contents/Resources/AlchemyJWTRequestProofKey"
invoke_artifact_validator \
    macos-directory \
    success \
    MAC_OS \
    "$mac_artifact" \
    "$valid_key_file"

assert_safari_fixture_excluded() {
    sfe_name=$1
    sfe_platform=$2
    sfe_source=$3
    sfe_resources=$4
    for sfe_kind in file symlink; do
        sfe_artifact="$test_root/$sfe_name-$sfe_kind"
        /usr/bin/ditto "$sfe_source" "$sfe_artifact"
        sfe_marker="$sfe_artifact/Products/Applications/Big Wallet.app/$sfe_resources/SafariVMRun.json"
        if [ "$sfe_kind" = file ]; then
            printf '%s' '{}' > "$sfe_marker"
        else
            /bin/ln -s "$test_root/missing-safari-descriptor" "$sfe_marker"
        fi
        invoke_artifact_validator "$sfe_name-$sfe_kind" failure "$sfe_platform" \
            "$sfe_artifact" "$valid_key_file"
        /usr/bin/grep -F 'Safari VM fixture products cannot be distributed' "$last_stderr" >/dev/null ||
            fail "$sfe_name-$sfe_kind failed without rejecting the Safari fixture"
    done
}

assert_safari_fixture_excluded ios-app-fixture IOS "$ios_artifact" .
assert_safari_fixture_excluded ios-extension-fixture IOS "$ios_artifact" 'PlugIns/Safari iOS.appex'
assert_safari_fixture_excluded visionos-app-fixture VISION_OS "$vision_artifact" .
assert_safari_fixture_excluded visionos-extension-fixture VISION_OS "$vision_artifact" 'PlugIns/Safari visionOS.appex'
assert_safari_fixture_excluded macos-app-fixture MAC_OS "$mac_artifact" Contents/Resources
assert_safari_fixture_excluded macos-extension-fixture MAC_OS "$mac_artifact" 'Contents/PlugIns/Safari macOS.appex/Contents/Resources'
assert_safari_fixture_excluded macos-helper-fixture MAC_OS "$mac_artifact" 'Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/Resources'

mac_reordered_artifact="$test_root/macOS reordered keychain groups"
/usr/bin/ditto "$mac_artifact" "$mac_reordered_artifact"
mac_reordered_app="$mac_reordered_artifact/Products/Applications/Big Wallet.app"
for reordered_bundle in \
    "$mac_reordered_app" \
    "$mac_reordered_app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app"
do
    /usr/libexec/PlistBuddy \
        -c "Set :keychain-access-groups:0 TESTTEAM.org.lil.wallet.rpc-auth" \
        -c "Set :keychain-access-groups:1 TESTTEAM.org.lil.keychain" \
        "$reordered_bundle/Contents/SignedEntitlements.plist"
done
invoke_artifact_validator \
    macos-reordered-keychain-groups success MAC_OS \
    "$mac_reordered_artifact" "$valid_key_file"

empty_outer_helpers_artifact="$test_root/macOS empty outer Helpers"
/usr/bin/ditto "$mac_artifact" "$empty_outer_helpers_artifact"
/bin/mkdir "$empty_outer_helpers_artifact/Products/Applications/Big Wallet.app/Contents/Helpers"
invoke_artifact_validator \
    macos-empty-outer-helpers success MAC_OS \
    "$empty_outer_helpers_artifact" "$valid_key_file"

legacy_index=0
for legacy_name in "Big Wallet.app" "Big Wallet Helper.app" "Big Wallet Ambient.app"; do
    legacy_index=$((legacy_index + 1))
    outer_helper_artifact="$test_root/macOS outer helper $legacy_index"
    /usr/bin/ditto "$mac_artifact" "$outer_helper_artifact"
    /bin/mkdir -p "$outer_helper_artifact/Products/Applications/Big Wallet.app/Contents/Helpers/$legacy_name"
    invoke_artifact_validator \
        "macos-stale-outer-helper-$legacy_index" failure MAC_OS \
        "$outer_helper_artifact" "$valid_key_file"
done

missing_sandbox_artifact="$test_root/macOS missing app sandbox"
/usr/bin/ditto "$mac_artifact" "$missing_sandbox_artifact"
/usr/libexec/PlistBuddy \
    -c "Delete :com.apple.security.app-sandbox" \
    "$missing_sandbox_artifact/Products/Applications/Big Wallet.app/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-missing-app-sandbox failure MAC_OS \
    "$missing_sandbox_artifact" "$valid_key_file"

wrong_app_group_artifact="$test_root/macOS wrong helper app group"
/usr/bin/ditto "$mac_artifact" "$wrong_app_group_artifact"
/usr/libexec/PlistBuddy \
    -c "Set :com.apple.security.application-groups:0 TESTTEAM.group.org.lil.wrong" \
    "$wrong_app_group_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-wrong-helper-app-group failure MAC_OS \
    "$wrong_app_group_artifact" "$valid_key_file"

missing_keychain_group_artifact="$test_root/macOS missing extension keychain group"
/usr/bin/ditto "$mac_artifact" "$missing_keychain_group_artifact"
/usr/libexec/PlistBuddy \
    -c "Delete :keychain-access-groups:0" \
    "$missing_keychain_group_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-missing-extension-keychain-group failure MAC_OS \
    "$missing_keychain_group_artifact" "$valid_key_file"

source_keychain_group_artifact="$test_root/macOS extension source keychain group"
/usr/bin/ditto "$mac_artifact" "$source_keychain_group_artifact"
/usr/libexec/PlistBuddy \
    -c "Add :keychain-access-groups:1 string TESTTEAM.org.lil.keychain" \
    "$source_keychain_group_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-extension-source-keychain-group failure MAC_OS \
    "$source_keychain_group_artifact" "$valid_key_file"

wrong_apple_events_artifact="$test_root/macOS wrong Apple-events target"
/usr/bin/ditto "$mac_artifact" "$wrong_apple_events_artifact"
/usr/libexec/PlistBuddy \
    -c "Set :com.apple.security.temporary-exception.apple-events:0 org.lil.wallet" \
    "$wrong_apple_events_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-wrong-apple-events-target failure MAC_OS \
    "$wrong_apple_events_artifact" "$valid_key_file"

extra_apple_events_artifact="$test_root/macOS extra Apple-events target"
/usr/bin/ditto "$mac_artifact" "$extra_apple_events_artifact"
/usr/libexec/PlistBuddy \
    -c "Add :com.apple.security.temporary-exception.apple-events:1 string com.apple.Safari" \
    "$extra_apple_events_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-extra-apple-events-target failure MAC_OS \
    "$extra_apple_events_artifact" "$valid_key_file"

misplaced_apple_events_artifact="$test_root/macOS misplaced Apple-events exception"
/usr/bin/ditto "$mac_artifact" "$misplaced_apple_events_artifact"
/usr/libexec/PlistBuddy \
    -c "Add :com.apple.security.temporary-exception.apple-events array" \
    -c "Add :com.apple.security.temporary-exception.apple-events:0 string org.lil.wallet.ambient" \
    "$misplaced_apple_events_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/SignedEntitlements.plist"
invoke_artifact_validator \
    macos-helper-apple-events-exception failure MAC_OS \
    "$misplaced_apple_events_artifact" "$valid_key_file"

mac_pkg_source="$test_root/macOS pkg source"
mac_pkg="$test_root/macOS release.pkg"
/bin/mkdir -p "$mac_pkg_source"
/usr/bin/ditto "$mac_app" "$mac_pkg_source/Big Wallet.app"
/usr/bin/productbuild \
    --component "$mac_pkg_source/Big Wallet.app" /Applications \
    "$mac_pkg" >/dev/null
invoke_artifact_validator \
    macos-pkg \
    success \
    MAC_OS \
    "$mac_pkg" \
    "$valid_key_file"

missing_info_artifact="$test_root/macOS missing helper Info"
/usr/bin/ditto "$mac_artifact" "$missing_info_artifact"
/bin/rm "$missing_info_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/Info.plist"
invoke_artifact_validator \
    macos-missing-helper-info failure MAC_OS \
    "$missing_info_artifact" "$valid_key_file"

wrong_identifier_artifact="$test_root/macOS wrong helper identifier"
/usr/bin/ditto "$mac_artifact" "$wrong_identifier_artifact"
/usr/bin/plutil -replace CFBundleIdentifier -string org.lil.wallet.wrong \
    "$wrong_identifier_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/Info.plist"
invoke_artifact_validator \
    macos-wrong-helper-identifier failure MAC_OS \
    "$wrong_identifier_artifact" "$valid_key_file"

non_agent_artifact="$test_root/macOS helper not UI element"
/usr/bin/ditto "$mac_artifact" "$non_agent_artifact"
/usr/bin/plutil -replace LSUIElement -bool false \
    "$non_agent_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/Info.plist"
invoke_artifact_validator \
    macos-helper-not-ui-element failure MAC_OS \
    "$non_agent_artifact" "$valid_key_file"

missing_executable_artifact="$test_root/macOS missing helper executable"
/usr/bin/ditto "$mac_artifact" "$missing_executable_artifact"
/bin/rm "$missing_executable_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/MacOS/Big Wallet"
invoke_artifact_validator \
    macos-missing-helper-executable failure MAC_OS \
    "$missing_executable_artifact" "$valid_key_file"

version_mismatch_artifact="$test_root/macOS helper version mismatch"
/usr/bin/ditto "$mac_artifact" "$version_mismatch_artifact"
/usr/bin/plutil -replace CFBundleShortVersionString -string 1.0.98 \
    "$version_mismatch_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/Info.plist"
invoke_artifact_validator \
    macos-helper-version-mismatch failure MAC_OS \
    "$version_mismatch_artifact" "$valid_key_file"

build_mismatch_artifact="$test_root/macOS helper build mismatch"
/usr/bin/ditto "$mac_artifact" "$build_mismatch_artifact"
/usr/bin/plutil -replace CFBundleVersion -string 147 \
    "$build_mismatch_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/Info.plist"
invoke_artifact_validator \
    macos-helper-build-mismatch failure MAC_OS \
    "$build_mismatch_artifact" "$valid_key_file"

invalid_signature_artifact="$test_root/macOS invalid helper signature"
/usr/bin/ditto "$mac_artifact" "$invalid_signature_artifact"
/usr/bin/touch "$invalid_signature_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/InvalidSignature"
invoke_artifact_validator \
    macos-invalid-helper-signature failure MAC_OS \
    "$invalid_signature_artifact" "$valid_key_file"

team_mismatch_artifact="$test_root/macOS helper team mismatch"
/usr/bin/ditto "$mac_artifact" "$team_mismatch_artifact"
printf '%s\n' OTHERTEAM \
    > "$team_mismatch_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app/Contents/SigningTeam"
invoke_artifact_validator \
    macos-helper-team-mismatch failure MAC_OS \
    "$team_mismatch_artifact" "$valid_key_file"

legacy_helper_artifact="$test_root/macOS legacy Helper name"
/usr/bin/ditto "$mac_artifact" "$legacy_helper_artifact"
/bin/mv \
    "$legacy_helper_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app" \
    "$legacy_helper_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet Helper.app"
invoke_artifact_validator \
    macos-legacy-helper-name failure MAC_OS \
    "$legacy_helper_artifact" "$valid_key_file"

legacy_ambient_artifact="$test_root/macOS legacy Ambient name"
/usr/bin/ditto "$mac_artifact" "$legacy_ambient_artifact"
/bin/mv \
    "$legacy_ambient_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app" \
    "$legacy_ambient_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet Ambient.app"
invoke_artifact_validator \
    macos-legacy-ambient-name failure MAC_OS \
    "$legacy_ambient_artifact" "$valid_key_file"

unexpected_helper_artifact="$test_root/macOS unexpected helper"
/usr/bin/ditto "$mac_artifact" "$unexpected_helper_artifact"
/bin/mkdir \
    "$unexpected_helper_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Unexpected.app"
invoke_artifact_validator \
    macos-unexpected-helper-without-proof failure MAC_OS \
    "$unexpected_helper_artifact" "$valid_key_file"

nested_helper_artifact="$test_root/macOS nested unexpected helper"
/usr/bin/ditto "$mac_artifact" "$nested_helper_artifact"
/bin/mkdir -p \
    "$nested_helper_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Nested/Unexpected.app"
invoke_artifact_validator \
    macos-nested-unexpected-helper failure MAC_OS \
    "$nested_helper_artifact" "$valid_key_file"

nested_symlink_artifact="$test_root/macOS nested helper symlink"
/usr/bin/ditto "$mac_artifact" "$nested_symlink_artifact"
nested_symlink_target="$nested_symlink_artifact/helper-target"
/bin/mkdir -p "$nested_symlink_target/Unexpected.app"
/bin/ln -s "$nested_symlink_target" \
    "$nested_symlink_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Nested"
invoke_artifact_validator \
    macos-nested-helper-symlink failure MAC_OS \
    "$nested_symlink_artifact" "$valid_key_file"

multiple_helpers_artifact="$test_root/macOS multiple helpers"
/usr/bin/ditto "$mac_artifact" "$multiple_helpers_artifact"
/usr/bin/ditto \
    "$multiple_helpers_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app" \
    "$multiple_helpers_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet Helper.app"
invoke_artifact_validator \
    macos-multiple-helper-apps failure MAC_OS \
    "$multiple_helpers_artifact" "$valid_key_file"

symlink_helper_artifact="$test_root/macOS symlink helper"
/usr/bin/ditto "$mac_artifact" "$symlink_helper_artifact"
/bin/mv \
    "$symlink_helper_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app" \
    "$symlink_helper_artifact/helper-target"
/bin/ln -s "$symlink_helper_artifact/helper-target" \
    "$symlink_helper_artifact/Products/Applications/Big Wallet.app/Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app"
invoke_artifact_validator \
    macos-symlink-helper failure MAC_OS \
    "$symlink_helper_artifact" "$valid_key_file"

/bin/ln -s "$valid_key_file" "$mac_artifact/UnexpectedProofLink"
invoke_artifact_validator \
    ignores-unrelated-symlink \
    success \
    MAC_OS \
    "$mac_artifact" \
    "$valid_key_file"

if /usr/bin/grep -F "$valid_key" \
    "$logs_directory"/*.stdout "$logs_directory"/*.stderr \
    >/dev/null 2>&1
then
    fail "the request-proof key leaked into command output"
fi
if /usr/bin/grep -F "$other_key" \
    "$logs_directory"/*.stdout "$logs_directory"/*.stderr \
    >/dev/null 2>&1
then
    fail "a mismatched request-proof key leaked into command output"
fi

assert_count() {
    expected_count=$1
    needle=$2
    file=$3
    actual_count=$(
        /usr/bin/grep -F -c -- "$needle" "$file" || true
    )
    [ "$actual_count" -eq "$expected_count" ] ||
        fail "unexpected project occurrence count for $needle"
}

assert_bundle_phase_after_cleanup() {
    target_id=$1
    cleanup_id=$2
    bundle_id=$3
    description=$4

    /usr/bin/awk \
        -v target_id="$target_id" \
        -v cleanup_id="$cleanup_id" \
        -v bundle_id="$bundle_id" '
        !active && $1 == target_id && index($0, " = {") {
            active = 1
        }
        active && /^[[:space:]]*buildPhases = \(/ {
            in_phases = 1
            next
        }
        in_phases && $1 == cleanup_id {
            cleanup_line = NR
            cleanup_count += 1
        }
        in_phases && $1 == bundle_id {
            bundle_line = NR
            bundle_count += 1
        }
        in_phases && /^[[:space:]]*\);/ {
            finished = 1
            exit
        }
        active && /^\t\t};/ {
            exit
        }
        END {
            if (!finished ||
                cleanup_count != 1 ||
                bundle_count != 1 ||
                bundle_line != cleanup_line + 1) {
                exit 1
            }
        }
    ' "$project_file" ||
        fail "$description request-proof phase is misplaced"
}

assert_count \
    7 \
    "/* Bundle Alchemy JWT Request Proof Key */ = {" \
    "$project_file"
assert_count \
    7 \
    'name = "Bundle Alchemy JWT Request Proof Key";' \
    "$project_file"
assert_count \
    0 \
    'ALCHEMY_JWT_REQUEST_PROOF_KEY_FILE' \
    "$project_file"
assert_count \
    7 \
    '"$(SRCROOT)/Scripts/alchemy_jwt_request_proof_key.sha256",' \
    "$project_file"
assert_count \
    7 \
    '"$(SRCROOT)/Scripts/alchemy_jwt_request_proof_key_common.sh",' \
    "$project_file"
assert_count \
    7 \
    '"$(SRCROOT)/Scripts/alchemy_login_keychain_supervisor.pl",' \
    "$project_file"
assert_count \
    7 \
    '"$(SRCROOT)/Scripts/bundle_alchemy_jwt_request_proof_key.sh",' \
    "$project_file"
assert_count \
    7 \
    '"$(SRCROOT)/Scripts/validate_alchemy_jwt_request_proof_key.sh",' \
    "$project_file"
assert_count \
    7 \
    '"$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/AlchemyJWTRequestProofKey",' \
    "$project_file"
assert_count \
    7 \
    'shellScript = "set -e\n/bin/sh \"$SRCROOT/Scripts/bundle_alchemy_jwt_request_proof_key.sh\"\n";' \
    "$project_file"

for phase_id in \
    2FA6A0010000000000000001 \
    2FA6A0010000000000000002 \
    2FA6A0010000000000000003 \
    2FA6A0010000000000000004 \
    2FA6A0010000000000000005 \
    2FA6A0010000000000000006 \
    2FA6A0010000000000000007
do
    /usr/bin/awk -v phase_id="$phase_id" '
        index($0, phase_id " /*") && index($0, " = {") {
            active = 1
        }
        active &&
            index($0, "ALCHEMY_JWT_REQUEST_PROOF_KEY_FILE") {
            legacy_key_input = 1
        }
        active && /alwaysOutOfDate = 1;/ {
            always_out_of_date += 1
        }
        active && /showEnvVarsInLog = 0;/ {
            hidden_environment = 1
        }
        active && /^		};/ {
            exit
        }
        END {
            if (!hidden_environment ||
                always_out_of_date != 1 ||
                legacy_key_input) {
                exit 1
            }
        }
    ' "$project_file" ||
        fail "$phase_id does not safely declare the dynamic key input"
done

assert_bundle_phase_after_cleanup \
    2C09CB9E273979C1009AD39B \
    516B2583C21E4F89B3F786DA \
    2FA6A0010000000000000001 \
    "Safari macOS"
assert_bundle_phase_after_cleanup \
    2C17BDC92D3D007E0015C58B \
    AB014F43D7D74AA2A57639E3 \
    2FA6A0010000000000000002 \
    "Big Wallet visionOS"
assert_bundle_phase_after_cleanup \
    2C19953B2674C4B900A8E370 \
    E912C196422D43E2A14A6C26 \
    2FA6A0010000000000000003 \
    "Big Wallet macOS"
assert_bundle_phase_after_cleanup \
    2C5FF96E26C84F7B00B32ACC \
    4EC946B2766C4F89AE45F6A5 \
    2FA6A0010000000000000004 \
    "Big Wallet iOS"
assert_bundle_phase_after_cleanup \
    2C60546E2D529A9A00779570 \
    A0FB2A7A814343849A35549C \
    2FA6A0010000000000000005 \
    "Safari visionOS"
assert_bundle_phase_after_cleanup \
    2CB9B54E2FA23F0600F094FB \
    D8E7DDB615794095B0AE5890 \
    2FA6A0010000000000000006 \
    "Big Wallet Ambient"
assert_bundle_phase_after_cleanup \
    2CCEB82C27594E2A00768473 \
    0F74DBBAAD154CE0816A24C8 \
    2FA6A0010000000000000007 \
    "Safari iOS"

assert_count \
    0 \
    'Scripts/validate_alchemy_jwt_request_proof_key.sh' \
    "$publish_script"
assert_count \
    1 \
    'validate_alchemy_release_inputs' \
    "$publish_script"
assert_count \
    0 \
    '--xcodebuild-flag="ALCHEMY_JWT_REQUEST_PROOF_KEY_FILE=$proof_key_file"' \
    "$publish_script"
assert_count \
    2 \
    'Scripts/assert_bundled_alchemy_jwt_request_proof_key.sh' \
    "$publish_script"

printf '%s\n' "Alchemy JWT request-proof key packaging regression tests: PASS"
