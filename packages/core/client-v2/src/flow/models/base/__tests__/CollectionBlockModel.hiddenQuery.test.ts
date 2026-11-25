/**
 * This file is part of the NocoBase (R) project.
 * Copyright (c) 2020-2024 NocoBase Co., Ltd.
 * Authors: NocoBase Team.
 *
 * This project is dual-licensed under AGPL-3.0 and NocoBase Commercial License.
 * For more information, please refer to: https://www.nocobase.com/agreement.
 */

import { describe, expect, it, vi } from 'vitest';
import { FlowEngine, MultiRecordResource } from '@nocobase/flow-engine';
import '../../../index';
import { CollectionBlockModel } from '../CollectionBlockModel';

class DummyResource extends MultiRecordResource<any> {
  override async refresh(): Promise<void> {}
}

class DummyTableBlockModel extends CollectionBlockModel {
  createResource(ctx: any) {
    return ctx.createResource(DummyResource);
  }
}

function setup() {
  const engine = new FlowEngine();
  const location = { search: '' };
  engine.context.defineProperty('location', { value: location });
  engine.registerModels({ DummyTableBlockModel });
  engine.dataSourceManager.getDataSource('main').addCollection({
    name: 'roles',
    filterTargetKey: 'id',
    fields: [{ name: 'id', type: 'integer', interface: 'number' }],
  });
  const model = engine.createModel<DummyTableBlockModel>({
    uid: 'table',
    use: 'DummyTableBlockModel',
    stepParams: {
      resourceSettings: { init: { dataSourceKey: 'main', collectionName: 'roles' } },
    },
  });
  return { engine, model, location };
}

describe('CollectionBlockModel query signature while hidden', () => {
  it('refreshes on activation when the query changed while the block was hidden', () => {
    const { model, location } = setup();
    const rerender = vi.spyOn(model, 'rerender').mockResolvedValue(undefined);
    (model as any).hidden = true;
    (model as any).previousBeforeRenderHash = '';

    location.search = '?filter=changed';
    model.onActive();
    expect(rerender).not.toHaveBeenCalled();

    (model as any).hidden = false;
    model.onActive();
    expect(rerender).toHaveBeenCalledTimes(1);
  });

  it('does not keep refreshing on repeated activations with the same query', () => {
    const { model } = setup();
    const rerender = vi.spyOn(model, 'rerender').mockResolvedValue(undefined);
    (model as any).hidden = false;
    (model as any).previousBeforeRenderHash = 'seed';

    model.onActive();
    expect(rerender).toHaveBeenCalledTimes(1);
    model.onActive();
    expect(rerender).toHaveBeenCalledTimes(1);
  });
});
