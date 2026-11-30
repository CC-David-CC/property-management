import { describe, expect, it } from 'vitest';
import { coversUnit, scopeError } from '../src/core/lease-spaces.js';
import { occupancy, overlappingLease, unitLeases } from '../src/core/leases.js';
import { rentRoll, vacancy } from '../src/core/reports.js';
import { validateBackup, BACKUP_FORMAT } from '../src/core/backup.js';
import { ACC } from '../src/core/accounts.js';

const lease = { id:'lease', unitId:'warehouse', additionalUnitIds:['bay'], propertyId:'site', start:'2027-06-01',
  type:'fixed', end:'2028-05-31', tenantIds:['resident'], recurring:[{accountId:ACC.rent,amount:360000,start:'2027-06-01'}],
  guarantees:[{partyId:'surety',unitId:'bay'}] };
const collections = { properties:[{id:'site', name:'Court'}],
  units:['warehouse','bay','yard'].map(id=>({id,name:id,propertyId:'site'})),
  tenants:[{id:'resident',firstName:'Tenant'},{id:'surety',firstName:'Surety'}], leases:[lease] };
const store = { all: key=>collections[key] || [], get:(key,id)=>collections[key]?.find(r=>r.id===id) };
const date = '2027-06-15';

describe('one lease covering multiple units', () => {
  it('occupies each covered unit and leaves the other unit available', () => {
    expect([...occupancy([lease],date).keys()]).toEqual(['warehouse','bay']);
    expect(unitLeases(store,'bay')).toEqual([lease]);
    expect(coversUnit(lease,'yard')).toBe(false);
    expect(vacancy(store,{},{today:date}).rows.map(r=>r.unitId)).toEqual(['yard']);
  });
  it('shows both occupied spaces with one rent, deposit and balance', () => {
    const result=rentRoll(store,{}, {today:date,ledger:{lease:()=>({deposits:90000,balance:180000})}});
    expect(result.totals).toMatchObject({occupied:2,vacant:1,rent:360000,deposit:90000,balance:180000});
    expect(result.rows.find(r=>r.unitId==='bay')).toMatchObject({leaseId:'lease',status:'occupied',rent:0,deposit:0,balance:0});
  });
  it('checks all covered units with inclusive date boundaries', () => {
    const next={id:'other',unitId:'yard',additionalUnitIds:['bay'],start:'2028-05-31',type:'at-will'};
    expect(overlappingLease([lease],next)).toBe(lease);
    expect(overlappingLease([lease],{...next,start:'2028-06-01'})).toBeUndefined();
    expect(overlappingLease([{...lease,draft:true}],next)).toBeUndefined();
    const backup={format:BACKUP_FORMAT,version:1,collections:{...collections,leases:[lease,next]}};
    expect(validateBackup(backup).ok).toBe(false);
  });
  it('accepts a nonresident guarantor for one space and rejects invalid pairings', () => {
    const units=new Set(collections.units.map(u=>u.id)), parties=new Set(['resident','surety']);
    expect(scopeError(lease,units,parties)).toBe('');
    for(const override of [{additionalUnitIds:['warehouse']},{additionalUnitIds:null},
      {guarantees:[{partyId:'surety',unitId:'yard'}]},{guarantees:[{partyId:'missing',unitId:'bay'}]},
      {guarantees:[...lease.guarantees,...lease.guarantees]}]) {
      expect(scopeError({...lease,...override},units,parties)).toBeTruthy();
    }
  });
});
