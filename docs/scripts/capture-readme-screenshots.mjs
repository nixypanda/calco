#!/usr/bin/env node

// Capture the README screenshots; run through `just screenshots`. --web or --ios
// retakes only that side. The AI chat shots need the provider in CALCO_CONFIG_FILE.

import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { delay, evaluate, typeIntoInput } from "./lib/cdp.mjs";
import {
  captureIos,
  captureWeb,
  clickNamed,
  DemoApi,
  freePort,
  localDate,
  parsePlatforms,
  TIME_ZONE,
  waitForContent,
  withDemo,
} from "./lib/readme-shots.mjs";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const OUTPUT = path.join(REPO_ROOT, "docs/images/readme");
const TODAY = localDate();
const CHAT_PROMPT = "I had two boiled eggs and a banana for breakfast";

// Per 100 g: kcal, protein, carbs, fat, fibre, sugar, saturated fat, sodium (mg).
const FOODS = {
  oats: ["Rolled oats", 379, 13.2, 67.7, 6.5, 10.1, 1, 1.1, 6],
  yogurt: ["Greek yogurt, plain", 97, 9, 4, 5, 0, 4, 2.4, 35],
  blueberries: ["Blueberries", 57, 0.7, 14.5, 0.3, 2.4, 10, 0, 1],
  chicken: ["Chicken breast, grilled", 165, 31, 0, 3.6, 0, 0, 1, 74],
  thigh: ["Chicken thigh, roasted", 209, 26, 0, 10.9, 0, 0, 3, 88],
  soup: ["Chicken noodle soup", 36, 2.5, 4.2, 1, 0.4, 0.5, 0.3, 343],
  tikka: ["Chicken tikka", 148, 23.5, 3.1, 4.4, 0.7, 1.8, 1.4, 390],
  drumstick: ["Chicken drumstick, roasted", 172, 28.3, 0, 5.7, 0, 0, 1.5, 95],
  chickenSalad: ["Chicken salad", 190, 14, 4.6, 12.7, 0.7, 2.1, 2.3, 310],
  rice: ["Basmati rice, cooked", 130, 2.7, 28.2, 0.3, 0.4, 0.1, 0.1, 1],
  broccoli: ["Broccoli, steamed", 35, 2.4, 7.2, 0.4, 3.3, 1.4, 0.1, 41],
  oil: ["Olive oil", 884, 0, 0, 100, 0, 0, 13.8, 2],
  apple: ["Apple", 52, 0.3, 13.8, 0.2, 2.4, 10.4, 0, 1],
  almonds: ["Almonds", 579, 21.2, 21.6, 49.9, 12.5, 4.4, 3.8, 1],
  egg: ["Egg, boiled", 155, 12.6, 1.1, 10.6, 0, 1.1, 3.3, 124],
  banana: ["Banana", 89, 1.1, 22.8, 0.3, 2.6, 12.2, 0.1, 1],
};
const NUTRIENT_CODES = [
  "ENERGY_KCAL",
  "PROTEIN_G",
  "CARBS_G",
  "FAT_G",
  "FIBER_G",
  "SUGAR_G",
  "SATURATED_FAT_G",
  "SODIUM_MG",
];

async function main() {
  const platforms = parsePlatforms(process.argv.slice(2));
  await withDemo(async ({ directory, start }) => {
    const databaseUrl = `sqlite://${path.join(directory, "calco.db")}`;
    execFileSync("just", ["migrate-backend"], {
      cwd: REPO_ROOT,
      env: { ...process.env, DATABASE_URL: databaseUrl },
      stdio: ["ignore", "ignore", "inherit"],
    });
    const backendUrl = await startServer(start, "just", ["dev-backend"], "/api/health", (port) => ({
      cwd: REPO_ROOT,
      env: { DATABASE_URL: databaseUrl, APP_HOST: "127.0.0.1", APP_PORT: String(port) },
    }));
    const api = new DemoApi(backendUrl);
    const demo = await seed(api);

    if (platforms.web) {
      const webUrl = await startServer(start, "npm", ["run", "dev"], "/", (port) => ({
        args: ["--", "--host", "127.0.0.1", "--port", String(port)],
        cwd: path.join(REPO_ROOT, "frontend-web"),
        env: { API_TARGET: backendUrl },
      }));
      await captureWeb({
        baseUrl: webUrl,
        cookie: api.cookie,
        shots: webShots(demo),
        output: OUTPUT,
      });
    }
    if (platforms.ios) {
      await captureIos({
        iosDirectory: path.join(REPO_ROOT, "frontend-ios"),
        app: "CalCo",
        test: "CalCoUITests/CalCoReadmeUITests/testReadmeTour",
        environment: {
          CALCO_README_BASE_URL: backendUrl,
          CALCO_README_SESSION: api.sessionToken,
          CALCO_README_FOOD_ID: demo.chicken,
          CALCO_README_MEAL_ID: demo.meal,
          CALCO_README_CUSTOM_FOOD_ID: demo.granola,
          CALCO_README_CHAT_PROMPT: CHAT_PROMPT,
        },
        output: OUTPUT,
      });
    }
  });
}

async function startServer(start, command, args, readyPath, options) {
  const port = await freePort();
  const { args: extra = [], ...rest } = options(port);
  const url = `http://127.0.0.1:${port}`;
  await start(command, [...args, ...extra], { ...rest, url: `${url}${readyPath}` });
  return url;
}

async function seed(api) {
  const admin = { username: "admin", password: "readme-demo-admin" };
  await api.send("POST", "/api/auth/bootstrap/admin", admin);
  await api.send("POST", "/api/auth/login", admin);
  await importFoods(api);
  const user = { username: "maya", password: "readme-demo-maya" };
  await api.send("POST", "/api/admin/users", {
    username: user.username,
    display_name: "Maya",
    initial_password: user.password,
  });
  await api.send("POST", "/api/auth/login", user);

  const ids = {};
  for (const [key, [name]] of Object.entries(FOODS)) {
    const query = encodeURIComponent(name);
    const { items } = await api.send("GET", `/api/foods/search?q=${query}&scope=all`);
    ids[key] = items.find((item) => item.name === name).id;
  }
  await api.send("PUT", "/api/goal", {
    local_date: TODAY,
    device_timezone: TIME_ZONE,
    calorie_target: "2000",
    protein_target_g: "120",
    carbs_target_g: "245",
    fat_target_g: "60",
  });
  const granola = await api.send("POST", "/api/foods/custom", {
    name: "Homemade granola",
    brand: "Maya's kitchen",
    categories: ["Breakfast"],
    default_quantity: "45",
    default_unit: "g",
    nutrients: nutrientRows([452, 11, 54, 21, 7.5, 16, 3.2, 28]).map(([code, amount]) => ({
      code,
      amount_per_100g: String(amount),
    })),
    servings: [{ unit: "serving", grams_per_unit: "45" }],
  });
  const component = (key, amount) => ({
    item: { type: "product", id: ids[key] },
    quantity: { amount: String(amount), unit: "g" },
  });
  const meal = await api.send("POST", "/api/meals", {
    name: "Chicken rice bowl",
    notes: "Two lunches. Pack the rice separately.",
    total_quantity: null,
    components: [component("chicken", 300), component("rice", 360), component("broccoli", 180)],
  });

  const log = (daysAgo, slot, key, amount) => ({
    log_date: localDate(daysAgo),
    meal_slot: slot,
    device_timezone: TIME_ZONE,
    ...component(key, amount),
  });
  const items = [
    log(0, "breakfast", "oats", 60),
    log(0, "breakfast", "yogurt", 150),
    log(0, "breakfast", "blueberries", 80),
    log(0, "lunch", "chicken", 150),
    log(0, "lunch", "rice", 180),
    log(0, "lunch", "broccoli", 90),
    log(0, "lunch", "oil", 10),
    log(0, "snack", "apple", 180),
    log(0, "snack", "almonds", 20),
    log(1, "dinner", "tikka", 200),
    log(1, "dinner", "rice", 200),
  ];
  for (const item of items) await api.send("POST", "/api/logs", item);
  return { chicken: ids.chicken, meal: meal.id, granola: granola.id };
}

async function importFoods(api) {
  const source = "USDA";
  const foods = Object.entries(FOODS);
  const rows = (perFood) => ({ rows: foods.flatMap(perFood) });
  const job = await api.send("POST", "/api/imports", { source });
  await api.send(
    "POST",
    `/api/imports/${job.id}/foods`,
    rows(([key, [name]]) => [{ source, source_id: key, name }]),
  );
  await api.send(
    "POST",
    `/api/imports/${job.id}/nutrients`,
    rows(([key, [, ...amounts]]) =>
      nutrientRows(amounts).map(([code, amount]) => ({
        source,
        source_id: key,
        nutrient_code: code,
        amount_per_100g: String(amount),
      })),
    ),
  );
  await api.send("POST", `/api/imports/${job.id}/commit`);
}

function nutrientRows(amounts) {
  return amounts.map((amount, index) => [NUTRIENT_CODES[index], amount]);
}

function webShots({ chicken, meal, granola }) {
  const slot = `date=${TODAY}&meal_slot=lunch`;
  const searchChicken = async (page) => {
    await clickNamed(page, "All");
    await typeIntoInput(page, "chicken");
    await waitForContent(page, "Chicken tikka");
    await delay(400);
  };
  return [
    { name: "web-diary", path: `/home?date=${TODAY}`, waitFor: "Rolled oats" },
    {
      name: "web-food-search",
      path: `/search?${slot}`,
      waitFor: "All",
      prepare: searchChicken,
    },
    { name: "web-food-nutrition", path: `/foods/${chicken}?${slot}`, waitFor: "Chicken breast" },
    { name: "web-meal-builder", path: `/meals/${meal}/edit`, waitFor: "Broccoli" },
    { name: "web-custom-food", path: `/foods/custom/${granola}/edit`, waitFor: "Homemade granola" },
    { name: "web-ai-chat", path: "/ai", waitFor: "What did you eat?", prepare: askAssistant },
    {
      name: "desktop-diary-search",
      path: `/search?${slot}`,
      waitFor: "Rolled oats",
      desktop: true,
      prepare: searchChicken,
    },
    {
      name: "desktop-food-detail",
      path: `/foods/${chicken}?${slot}`,
      waitFor: "Chicken breast",
      desktop: true,
    },
  ];
}

async function askAssistant(page) {
  await evaluate(
    page,
    `(() => {
      const input = document.querySelector("textarea");
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")
        .set.call(input, ${JSON.stringify(CHAT_PROMPT)});
      input.dispatchEvent(new Event("input", { bubbles: true }));
    })()`,
  );
  await delay(300);
  await clickNamed(page, "Send");
  await waitForContent(page, "Save ", 120_000);
  await delay(500);
}

await main();
