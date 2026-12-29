import {readFile} from "node:fs/promises";

const directory = new URL("../Packages/WalletRuntime/Tests/Support/Fixtures/", import.meta.url);

async function readFixture(name) {
    return JSON.parse(await readFile(new URL(name, directory), "utf8"));
}

export const readWireProtocolFixtures = () => readFixture("wire_protocol_contract.json");
export const readNativeResponseFixtures = () => readFixture("native_response_contract.json");
