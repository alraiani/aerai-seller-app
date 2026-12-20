# Plan: UK VAT returns

Status: revised 2026-12-19 after answers and a read-only look at production data. Nothing is built yet. The open questions are at the end.

> This plan describes software, not tax advice. The rules below come from HMRC guidance (sources at the end). Have a UK VAT adviser confirm the treatment before filing the first return built from these numbers.

## 1. Where we stand

**The facts:**
- **The seller is AERai Group LLC, US only.** It has no UK establishment, so the online marketplace rules apply.
- **VAT quarters end Jan / Apr / Jul / Oct** (Anna). The current period is **1 Nov 2026 – 31 Jan 2027, due 7 Mar 2027**.
- **The first UK sale was 11 Nov 2026** (`core.Order`). That makes the current period the **first return with sales on it**, and the earlier £0 returns were right. There are a few 2019 sales in old settlements, but they were long before the VAT registration (Nov 2023) and are not part of any return.
- **Amazon is collecting the VAT, as expected.** All 79 settled UK orders since November carry `ItemWithheldTax` lines (`MarketplaceFacilitatorVAT-Principal` / `-Shipping`). Amazon took the 20% the customer paid (£211.10 so far) and pays it to HMRC itself. Our side is a zero-rated sale to Amazon.
- **Stock comes in through Amazon Global Logistics**, with us as importer of record. It shows up in settlements as a single lump charge, `other-transaction / AGSGlobalInboundTransportation`, of **−£898.81 posted 2 Nov 2026**. Nothing in it separates freight, duty, and import VAT.
- **There are no other UK costs.** Everything else is on the settlements.
- **Filing stays in Anna.** HMRC only takes returns through software it recognizes for Making Tax Digital (MTD), and there is no HMRC web form, so this app produces the figures and you type them into Anna.

**What this quarter looks like so far** (settled lines posted 1 Nov – 14 Dec, a rough guide only: the real Box 6 comes from Amazon's VAT report by tax point):

| | £ |
|---|---|
| UK sales excluding VAT (principal + shipping − promotions − refunds) | 1,066.48 |
| VAT collected and paid by Amazon (not ours) | 211.10 |
| Amazon fees and ads (commission, FBA, storage, subscription, digital services fee, advertising) | 1,258.42 |
| AGL inbound transportation (freight + duty + import VAT, not split) | 898.81 |

So the return will most likely read **Box 1 £0** (or the import VAT, if it went through PVA), **Box 4 import VAT** (when we have the evidence), **Box 6 about £1–2k by January**, **Box 7 fees + ads + freight**, and **Box 5 £0 or a refund**.

The return's boxes:

| Box | Meaning | Source for us |
|---|---|---|
| 1 | VAT due on sales | £0 for marketplace-collected sales; + import VAT if it went through postponed VAT accounting (PVA) |
| 2, 8, 9 | Northern Ireland / EU only | 0 |
| 3 | Box 1 + Box 2 | computed |
| 4 | VAT reclaimed | Import VAT (C79 or PVA statement) + any VAT on Amazon's fees |
| 5 | Box 3 − Box 4 (negative = refund) | computed |
| 6 | Sales excluding VAT | Every UK sale, net of VAT, minus refunds (VAT report) |
| 7 | Purchases excluding VAT | Amazon fees, ads, AGL freight, import value (settlements + entries) |

## 2. Three things to find out (you, in Seller Central / HMRC)

1. **Import VAT on the AGL shipment.** We can only reclaim it with HMRC's evidence, never with the settlement figure. Look in two places:
   - the **AGL invoice** for that shipment in Seller Central (Send to Amazon / AGL shipment → invoice), which should split freight, duty, and import VAT;
   - whether the broker used **postponed VAT accounting**, in which case there is a **monthly PVA statement** in HMRC's **Customs Declaration Service (CDS)** for November 2026, under our EORI. If it didn't, a **C79** certificate should arrive by post.
   Which of the two applies decides whether import VAT goes in Box 1 *and* Box 4 (PVA, nets to zero) or **Box 4 only (a refund)**. If the broker charged it to us without our EORI or VAT number, it may not be reclaimable at all, which is worth knowing before the next shipment.
2. **VAT on Amazon's fees.** Settlement fee lines don't show whether UK VAT is included. For a US business we expect **no UK VAT** (services to a business outside the UK are outside UK VAT), but open **one Seller Fee Invoice** (Seller Central UK → Reports → Tax Document Library → Seller Fee Invoices) and **one Amazon Ads invoice** (Advertising console → Billing → Invoices) and check for a VAT line. If there's none, fees count in Box 7 at their full amount and nothing goes in Box 4. If there is one, the VAT goes in Box 4 and only the net in Box 7.
3. **Business (B2B) orders.** The UK orders report shows **2 business orders** so far (2 and 8 Dec, £15.07 + £2.51 VAT each, no business price). They aren't settled yet. The VAT report will show whether Amazon collected the VAT or the buyer gave a VAT number (reverse charge). Either way they go in Box 6 with no VAT in Box 1, so nothing to do except confirm.

## 3. New data the app needs

### 3a. Sync: Amazon VAT Transactions Report (Box 6)

`GET_VAT_TRANSACTION_DATA` is Amazon's line-by-line VAT record. Each row carries the transaction type (sale, refund, FC transfer, inbound, …), the tax calculation date, the order, SKU and quantity, net/VAT/gross amounts, the rate, **who was responsible for the VAT (marketplace or seller)**, B2B/B2C and the buyer's VAT number, ship-from/ship-to country, and the tax reporting scheme.

- New `AmazonReportType.VatTransactions`, requested like the other reports (category *Settlements & payments*).
- **Restricted:** needs the **Tax Invoicing (Restricted)** role, which you've approved requesting, and a **Restricted Data Token** for `getReportDocument`. That means adding a `tokens.createRestrictedDataToken` step to the report pipeline; nothing uses one today.
- **Monthly**: a month is only available from the **3rd of the next month**. The default schedule (disabled) runs monthly on the 5th for the previous month, and it can be backfilled a month at a time.
- It **ignores the marketplace id** (it returns every UK/EU store). Promotion keeps the GB rows under the UK marketplace and skips the rest, like the orders report's channel guard.
- Flow: blob `vattransactions/` → `stg.VatTransactionRow` → `core.usp_PromoteImportBatch` → `core.VatTransaction`, upserted by Amazon's transaction event id, so re-pulling a month is harmless.
- **Until the role is approved**: download the monthly VAT Transactions Report from Seller Central (Reports → Tax Document Library) and upload it on the Import page or to `vattransactions/yyyy/MM/dd/` + Refresh from blobs. Same parser, same tables. **November 2026 is the first month needed** (available now). December will be available from 3 Jan, January from 3 Feb.
- **Fallback if Amazon refuses the role:** build Box 6 from settlements and the orders report instead (net = `Principal` + `Shipping` + promotions, the VAT taken from the withheld lines). It is good enough for a small quarter, but it's dated by when each line was posted rather than the sale's tax point, so it's a fallback only.

### 3b. Settlements (already synced): Box 7 and the cross-check

Since every UK cost is on the settlements, they become a real source for **Box 7**:
- Fees: `ItemFees` (commission, FBA per-unit, digital services fee, shipping chargeback, and their refunds), `FBAFees`, storage, subscription.
- Advertising: `ServiceFee / Cost of Advertising`.
- Inbound freight: `AGSGlobalInboundTransportation`, **less the duty and import VAT** in it once the AGL invoice split is entered (customs duty isn't a purchase for Box 7, and import VAT is claimed in Box 4).

Each line counts in the quarter its **posted date** falls in (UK local days). Which settlement lines count as purchases is a rule kept in one place (a `rpt.vw_VatSettlementLine` view over `rpt.vw_SettlementLine`, so it follows the existing categories), with any VAT on fees applied from a setting (see 2.2).

The same lines give the **reconciliation**: the VAT Amazon says it collected (VAT report) against what it withheld in settlements (`ItemWithheldTax`) for the period.

### 3c. Manual entries: import evidence and corrections

These are much smaller now that there are no other UK costs:
- **Import VAT**: kind *PVA* (counts in Box 1 and Box 4) or *C79 / paid* (Box 4 only), with the month, amount, reference, the AGL shipment it belongs to, and an optional PDF in blob storage.
- **AGL split**: duty and import VAT for an `AGSGlobalInboundTransportation` charge, so Box 7 only counts the freight.
- **Corrections**: a signed amount on any box, note required.

Table `core.VatEntry` (kind, date, net, VAT, reference, linked settlement line, note, document path, who/when). Mistakes get a reversal, never an edit, like the home-stock ledger.

## 4. Rules (Application `Vat/`, pure and unit-tested)

- **`VatSettings`** (per marketplace; only the UK has it): VAT number, quarter end months (Jan/Apr/Jul/Oct), registration date (Nov 2023), UK-established (no), and whether Amazon fees carry UK VAT (set after question 2.2).
- **`VatPeriodCalculator`**: quarter dates from the end months, and the due date (one month and seven days after the end: 31 Jan → 7 Mar).
- **`VatReturnBuilder`**: VAT transactions + settlement purchase lines + entries → the nine boxes, each with a breakdown by kind. Everything is GBP, so there are no exchange rates involved.
- **Readiness checks**, shown as warnings so a quarter can't look complete when it isn't:
  - a month of the quarter whose VAT report isn't loaded;
  - an AGL charge in the quarter with no import-VAT entry against it;
  - a settlement period that ends before the quarter does (lines not paid out yet);
  - a difference in the reconciliation above a threshold.

## 5. The page: Bookkeeping → UK VAT

A new tab beside *QuickBooks export · Account mapping* (`_BookkeepingNav`), Operator only, shown when the selected marketplace has VAT settings (the UK).

**Returns list** (`/Bookkeeping/Vat`): one row per quarter since registration (Nov 2023), newest first, with period, due date, a status pill (*Open*, *Ready*, *Due in N days*, *Overdue*, *Filed*), and Boxes 6, 1, 4, and 5. The returns already filed as £0 show as *Filed*. Tiles show the next due date and the net for the year.

**Return page** (`/Bookkeeping/Vat/Return/2027-01`, named by the quarter's end month):
- **The boxes** in HMRC's order, as Anna asks for them, each with a copy button.
- **What made each box**, expanded underneath. Box 6, for example: marketplace-collected sales £X (N orders), B2B £Y, refunds −£Z. Box 7: fees, ads, freight. Each links to the lines, with a CSV export.
- **Readiness**: the checks above, each linking to its fix (upload a month's report, add the import VAT entry).
- **Reconciliation**: Amazon-collected VAT from the VAT report next to the VAT withheld in settlements.
- **Mark as filed**: enter what you submitted in Anna (prefilled), the date, and the reference. This saves a frozen copy in `core.VatReturn`, the way bookkeeping exports keep their file. If our numbers change after that, the page shows *Changed since filed* and suggests a correction on the next return. A filed return is never recalculated over.

**Download for Anna** (the main output; see section 5a): one button on the return page that produces Anna's own MTD spreadsheet already filled in, ready to submit through Anna.

**Entries page** (`/Bookkeeping/Vat/Entries`): import VAT, AGL splits, and corrections, with reversal.

**Reminder**: within 14 days of a due date that hasn't been marked filed, the bell and Notifications say so (worked out when the page loads, no polling).

## 5a. The Anna spreadsheet

Returns have been filed with Anna's MTD Excel templates (`VAT Returns/ANNA - VAT Filing Reports`). Anna notes on the template that **the spreadsheet is also your VAT record** under MTD, not just the nine totals. So the app should produce the whole workbook with every transaction in it, and Anna (or its Excel add-in) submits the boxes the workbook calculates. That also meets MTD's *digital links* rule: the figures go from Amazon's data to HMRC with no retyping.

**Which template.** Past filings used two of them interchangeably: the **Flat Rate** template (2022–2023, May 2024–Jul 2024, Nov 2024–Jan 2026, Aug–Oct 2026) and the **Cash Basis** template (Feb–Apr 2024, Aug–Oct 2024, May–Jul 2026). That never mattered because every return was empty. It matters now:
- **Flat Rate** works out Box 1 as a percentage of *all* VAT-inclusive turnover. Applied to our sales to Amazon, it would charge VAT on money Amazon has already paid VAT on. The template's Box 7 formula also only reads the first ~1,000 expense rows.
- **Cash Basis** dates each line by when it was paid, and has no invoice-date column.
- **Accrual** (`ANNA MTD XLS Template Accrual with add-in.xlsx`) is standard VAT accounting. It has invoice-date and paid-date columns and reads every row. **This is the one**: the registration is on standard accounting (confirmed). Use it from the Nov 2026 – Jan 2027 return on, and stop using the Flat Rate and Cash Basis templates.

**How the accrual template works out the boxes** (sheet *VAT Return*, from the Sales and Expenses sheets; columns A–I are invoice no., name, invoice date, paid date, net, VAT rate, VAT, total, option):
- Box 1 = all Sales VAT + the VAT on Expenses whose option is *Purchase of services from outside the UK*.
- Box 4 = all Expenses VAT.
- Box 6 = Sales net (+ reverse-charge services net).
- Box 7 = Expenses net.
- Boxes 2, 8, 9 come from the Northern Ireland / EU options, which we never use.

**What the app writes**, using our own transaction ids so every row traces back to the database:

| Sheet | One row per | Name | Net | VAT rate | Gives |
|---|---|---|---|---|---|
| Sales | VAT report sale or refund (refunds negative), by order | `Amazon (deemed supplier, VAT paid by Amazon)` or `Business customer (reverse charge)` | sale net of VAT | 0 | Box 6 |
| Sales | PVA statement (only if import VAT is postponed) | `HMRC postponed import VAT` | 0 | VAT written as the statement's amount | Box 1 |
| Expenses | settlement × fee category (commission, FBA fees, storage, subscription, digital services fee, advertising) | `Amazon` | fee amount (net of any VAT) | 0, or 20% if Amazon's invoices carry VAT | Box 7 (and 4) |
| Expenses | AGL shipment | `Amazon Global Logistics` | freight only (duty and import VAT split out) | 0 | Box 7 |
| Expenses | C79 or PVA statement | `HMRC import VAT` | customs value | VAT written as the certificate's amount | Box 4, Box 7 |

The title row is filled in (`AERai Group LLC – period end 31 Jan 2027`). The app works out the boxes itself with the same rounding as the template (Sales VAT rounded down, Expenses VAT rounded up, Boxes 6 and 7 rounded down to whole pounds). The return page shows those totals, and the export test checks that the workbook's own formulas give the same figures.

**Producing the file safely.** The template contains Anna's Excel add-in (an Office web extension), images, and formulas. ClosedXML may drop the add-in part when it saves, so the export uses the **Open XML SDK** directly on a copy of the template kept in the app. It only writes cell values in the Sales and Expenses sheets and leaves every other part as Anna made it. Formula cells get their **calculated values written in** and the workbook is marked to recalculate on open, so the totals are right both in Excel and for Anna's website, **which is how returns are submitted** (the upload may read the stored values without recalculating). The add-in can stay in the file; it does no harm. Before trusting the export, **upload one generated file to Anna and compare the boxes in its preview with the return page, without submitting**. If they differ, fix the export before the first real return.

The downloaded file is also stored on the filed return (with its SHA-256), so the record HMRC can ask for is exactly what was submitted.

## 6. Phases

1. **VAT transactions in the database**: report type, parser, `stg`/`core` tables, promotion, and the manual upload path, so November's report can be loaded straight away. Request the Tax Invoicing role now, since Amazon's review takes time.
2. **Settings, periods, settlement purchase lines, entries**: `VatSettings`, `VatPeriodCalculator`, the purchase-line view, and `core.VatEntry` with its page.
3. **The return and the Anna workbook**: `VatReturnBuilder`, returns list, return page with breakdowns, readiness, reconciliation, and **Download for Anna** (section 5a), tested against the template's formulas.
4. **Filing record and reminder**: *Mark as filed* (keeping the workbook that was submitted), snapshots, *changed since filed*, bell reminder.
5. **Live sync**: once Amazon grants the role, the RDT step and the monthly schedule.

Phases 1–3 need to be done (and the November–January reports loaded) before **7 Mar 2027**. Phase 4 and the live sync can follow.

## 7. Open questions

1. **Import VAT evidence** for the AGL shipment: is there a PVA statement in CDS or a C79, and what does the AGL invoice split out (2.1)?
2. **VAT on Amazon's fees and ads**: is there a VAT line on one fee invoice and one Ads invoice (2.2)?
3. **The VAT registration number**: to show on the page and in the filed record. Optional, since it's in Anna anyway.
4. **Who files**: is it only you, or should another user (an accountant, for example) get Operator access to these pages?
5. ~~Which VAT accounting scheme~~: **standard** (answered 2026-12-19), so the export uses the Accrual template.
6. ~~How you submit the spreadsheet~~: **uploaded on Anna's website** (answered 2026-12-19). The file must therefore carry its calculated values, because a website reading an upload may not recalculate formulas. The export test opens the generated file *without* recalculating and checks the cached box values, and the first real file is checked in Anna's upload preview before submitting.

## Sources

- [GOV.UK: VAT for overseas businesses using an online marketplace to sell goods in the UK](https://www.gov.uk/guidance/vat-overseas-businesses-using-an-online-marketplace-to-sell-goods-in-the-uk)
- [GOV.UK: Charging VAT when using an online marketplace to sell goods to customers in the UK](https://www.gov.uk/guidance/charging-vat-when-using-an-online-marketplace-to-sell-goods-to-customers-in-the-uk)
- [HMRC manual VATREG37210: non-established taxable persons, overseas sellers and online marketplaces](https://gov.uk/hmrc-internal-manuals/vat-registration-manual/vatreg37210)
- [HMRC community forum: deemed supply and Box 6](https://community.hmrc.gov.uk/customerforums/vat/3ed5fc83-dd0a-ef11-a81c-0022481b3247)
- [SP-API: Tax report types (GET_VAT_TRANSACTION_DATA)](https://developer-docs.amazon.com/sp-api/docs/report-type-values-tax)
- [SP-API: Tax Invoicing (Restricted) role](https://developer-docs.amazon.com/sp-api/docs/tax-invoicing-restricted-role)
- [SP-API changelog: VAT transaction report available from the 3rd of the month](https://developer-docs.amazon.com/sp-api/changelog/update-get_vat_transaction_data-now-includes-a-date-limitation-for-report-generation)
