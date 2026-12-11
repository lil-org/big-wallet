// ∅ 2026 lil org

import assert from "node:assert/strict";
import {readFile, readdir} from "node:fs/promises";
import test from "node:test";

const catalog = JSON.parse(await readFile(new URL(
    "../../Shared/Supporting Files/Localizable.xcstrings",
    import.meta.url
), "utf8"));
const extensionMessages = {
    private_browsing_unsupported: "Big Wallet requests are unavailable in Private Browsing.",
    transaction_submission_unknown: "Transaction submission status is unknown.",
};
const mappedLocales = {
    "es-419": "es_419",
    "pt-BR": "pt_BR",
    "pt-PT": "pt_PT",
    "zh-Hans": "zh_CN",
    "zh-Hant": "zh_TW",
    nb: "no",
};
const resources = new URL("../Resources/_locales/", import.meta.url);

for (const [messageName, source] of Object.entries(extensionMessages)) {
    test(`WebExtension ${messageName} matches every catalog locale`, async () => {
        const localizations = catalog.strings[source].localizations;
        const expectedDirectories = Object.keys(localizations).map(locale => {
            return mappedLocales[locale] || locale;
        }).sort();
        const entries = await readdir(resources, {withFileTypes: true});
        const actualDirectories = entries.filter(entry => entry.isDirectory())
            .map(entry => entry.name).sort();
        assert.deepEqual(actualDirectories, expectedDirectories);

        for (const [locale, localization] of Object.entries(localizations)) {
            assert.equal(localization.stringUnit.state, "translated");
            const directory = mappedLocales[locale] || locale;
            const messages = JSON.parse(await readFile(
                new URL(`${directory}/messages.json`, resources),
                "utf8"
            ));
            if (locale === "en") {
                assert.equal(messages[messageName].message, localization.stringUnit.value);
            } else {
                assert.deepEqual(messages[messageName], {message: localization.stringUnit.value});
                assert.deepEqual(Object.keys(messages).sort(), Object.keys(extensionMessages).sort());
            }
        }
    });
}

const networkRepairSources = [
    "Custom network data needs repair. Open Big Wallet and choose Repair Custom Networks in preferences. After repair, re-add the required network from the website, then retry.",
    "Repair Custom Networks",
    "Reset Custom Networks?",
    "Saved custom network data is damaged. Resetting will remove all custom networks, including any that still work. A backup of the original data will be kept, and you can add networks again.",
    "Custom Networks Are Ready",
    "Your saved custom networks loaded successfully. No repair is needed.",
    "Custom Networks Reset",
    "You can add custom networks again from a website.",
    "Could Not Repair Custom Networks",
    "Open Repair Custom Networks in preferences to try again.",
    "Your saved custom networks changed. Open Repair Custom Networks in preferences to review them again.",
];

test("network repair flow is translated for every supported catalog locale", () => {
    const locales = Object.keys(catalog.strings["Custom Networks"].localizations).sort();
    for (const source of networkRepairSources) {
        const localizations = catalog.strings[source].localizations;
        assert.deepEqual(Object.keys(localizations).sort(), locales, source);
        for (const locale of locales) {
            const unit = localizations[locale].stringUnit;
            assert.equal(unit.state, "translated", `${locale}: ${source}`);
            assert.equal(typeof unit.value, "string", `${locale}: ${source}`);
            assert.ok(unit.value.trim().length > 0, `${locale}: ${source}`);
            if (locale !== "en") { assert.notEqual(unit.value, source, `${locale}: ${source}`); }
        }
    }
});

test("network repair instructions use the localized repair menu label", () => {
    const labels = catalog.strings["Repair Custom Networks"].localizations;
    for (const source of networkRepairSources.filter(source => source.includes("in preferences"))) {
        for (const [locale, label] of Object.entries(labels)) {
            const message = catalog.strings[source].localizations[locale].stringUnit.value;
            assert.ok(message.includes(label.stringUnit.value), `${locale}: ${source}`);
        }
    }
});
