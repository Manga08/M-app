import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const sql = readFileSync(
  fileURLToPath(new URL("../../../supabase/migrations/20261201170000_integration_schedule_link_and_context_filters.sql", import.meta.url)),
  "utf8",
);

describe("assistant API schedule link and context filters", () => {
  it("keeps the schedule link server-owned when movements.save corrects a movement", () => {
    expect(sql).toContain("create or replace function private.integration_command(p_action text,p_data jsonb,p_operation uuid)");
    expect(sql).toMatch(/if p_action='movements\.save' then[\s\S]*entry\.movement-'recurring_occurrence_id'/);
    expect(sql).toMatch(/coalesce\(existing\.recurring_occurrence_id,occurrence\.id\)/);
    expect(sql).toMatch(/where existing\.user_id=actor and existing\.id=/);
  });

  it("repairs movements that already lost their schedule link without touching valid ones", () => {
    expect(sql).toMatch(/update public\.transactions movement\s+set recurring_occurrence_id=occurrence\.id/);
    expect(sql).toContain("and movement.recurring_occurrence_id is null");
    expect(sql).toMatch(/not exists\(\s*select 1 from public\.transactions other/);
  });

  it("does not send the shared month filter to the liabilities block", () => {
    expect(sql).toContain("create or replace function private.integration_read(p_action text,p_data jsonb)");
    expect(sql).toContain("if p_action='liabilities' then p_data:=coalesce(p_data,'{}')-'month'; end if;");
  });
});
