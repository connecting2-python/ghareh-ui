import { useCallback, useEffect, useRef, useState } from 'react';
import { useTranslation } from 'react-i18next';
import {
  Alert,
  Button,
  Checkbox,
  Empty,
  Form,
  Input,
  Modal,
  Select,
  Space,
  Spin,
  Switch,
  Tag,
  message,
} from 'antd';
import { KeyOutlined, ReloadOutlined } from '@ant-design/icons';

import { ClipboardManager, HttpUtil, IntlUtil } from '@/utils';
import {
  API_TOKEN_EXPIRY_DAYS,
  API_TOKEN_SCOPES,
  DEFAULT_API_TOKEN_EXPIRY_DAYS,
  apiTokenTimestampMilliseconds,
  parseApiTokenRows,
  parseCreatedApiToken,
} from '@/pages/settings/api-token';
import type { ApiTokenExpiryDays, ApiTokenRow, CreatedApiToken } from '@/pages/settings/api-token';
import './MyApiKeysPage.css';

const TOKEN_LIST_ENDPOINT = '/panel/api/setting/myApiTokens';
const TOKEN_CREATE_ENDPOINT = '/panel/api/setting/myApiTokens/create';

interface ApiMsg<T = unknown> {
  success?: boolean;
  msg?: string;
  obj?: T;
}

function mutationSet(current: ReadonlySet<number>, id: number, pending: boolean): Set<number> {
  const next = new Set(current);
  if (pending) next.add(id);
  else next.delete(id);
  return next;
}

interface CreateFormValues {
  name: string;
  scopes: string[];
  expiryDays: ApiTokenExpiryDays;
}

export default function MyApiKeysPage() {
  const { t } = useTranslation();
  const [modal, modalContextHolder] = Modal.useModal();
  const [messageApi, messageContextHolder] = message.useMessage();
  const [tokenForm] = Form.useForm<CreateFormValues>();

  const [apiTokens, setApiTokens] = useState<ApiTokenRow[]>([]);
  const [apiTokensLoading, setApiTokensLoading] = useState(true);
  const [apiTokensError, setApiTokensError] = useState('');
  const [pendingTokenIds, setPendingTokenIds] = useState<Set<number>>(() => new Set());
  const tokenListRequestRef = useRef(0);
  const pendingTokenIdsRef = useRef<Set<number>>(new Set());
  const creatingRef = useRef(false);

  const [createOpen, setCreateOpen] = useState(false);
  const [creating, setCreating] = useState(false);
  const [createdToken, setCreatedToken] = useState<CreatedApiToken | null>(null);
  const [createdTokenAcknowledged, setCreatedTokenAcknowledged] = useState(false);

  const loadApiTokens = useCallback(async () => {
    const requestId = ++tokenListRequestRef.current;
    setApiTokensLoading(true);
    setApiTokensError('');
    try {
      const msg = await HttpUtil.get<unknown>(TOKEN_LIST_ENDPOINT, undefined, { silent: true });
      if (requestId !== tokenListRequestRef.current) return;
      if (!msg?.success) {
        setApiTokensError(msg?.msg || t('pages.settings.security.apiTokenLoadError'));
        return;
      }
      const rows = parseApiTokenRows(msg.obj);
      if (!rows) {
        setApiTokensError(t('pages.settings.security.apiTokenInvalidResponse'));
        return;
      }
      setApiTokens(rows);
    } finally {
      if (requestId === tokenListRequestRef.current) setApiTokensLoading(false);
    }
  }, [t]);

  useEffect(() => {
    void loadApiTokens();
  }, [loadApiTokens]);

  function openCreateModal() {
    tokenForm.resetFields();
    tokenForm.setFieldsValue({
      name: '',
      scopes: ['clients:read'],
      expiryDays: DEFAULT_API_TOKEN_EXPIRY_DAYS,
    });
    setCreateOpen(true);
  }

  function closeCreateModal() {
    if (creating) return;
    setCreateOpen(false);
    tokenForm.resetFields();
  }

  async function createApiToken(values: CreateFormValues) {
    if (creatingRef.current) return;
    const name = values.name.trim();
    if (!name) {
      messageApi.error(t('pages.settings.security.apiTokenNameRequired'));
      return;
    }
    const scopes = values.scopes.filter((scope) => (API_TOKEN_SCOPES as readonly string[]).includes(scope));
    if (scopes.length === 0) {
      messageApi.error(t('pages.settings.security.apiTokenScopeRequired', { defaultValue: 'Select at least one scope.' }));
      return;
    }

    const expiresAt = values.expiryDays > 0
      ? Math.floor(Date.now() / 1000) + values.expiryDays * 24 * 60 * 60
      : 0;

    creatingRef.current = true;
    setCreating(true);
    try {
      const msg = await HttpUtil.post<unknown>(TOKEN_CREATE_ENDPOINT, { name, scopes, expiresAt }, { silentSuccess: true });
      if (!msg?.success) return;
      const created = parseCreatedApiToken(msg.obj);
      // A successful create mutates server state even if its response is
      // malformed. Always refresh so the representative can revoke that row.
      void loadApiTokens();
      if (!created) {
        messageApi.error(t('pages.settings.security.apiTokenCreateInvalidResponse'));
        return;
      }

      setCreatedToken(created);
      setCreatedTokenAcknowledged(false);
      setCreateOpen(false);
      tokenForm.resetFields();
    } finally {
      creatingRef.current = false;
      setCreating(false);
    }
  }

  async function copyToken(token: string) {
    const copied = await ClipboardManager.copyText(token);
    if (copied) messageApi.success(t('copySuccess'));
    else messageApi.error(t('pages.settings.security.apiTokenCopyFailed'));
  }

  function confirmDeleteToken(row: ApiTokenRow) {
    modal.confirm({
      title: `${t('delete')} “${row.name}”?`,
      content: t('pages.settings.security.apiTokenDeleteWarning'),
      okText: t('delete'),
      cancelText: t('cancel'),
      okType: 'danger',
      onOk: async () => {
        const msg = await HttpUtil.post(`/panel/api/setting/myApiTokens/delete/${row.id}`, undefined, {
          silentSuccess: true,
        }) as ApiMsg;
        if (msg?.success) {
          setApiTokens((current) => current.filter((token) => token.id !== row.id));
        }
      },
    });
  }

  async function toggleTokenEnabled(row: ApiTokenRow) {
    if (pendingTokenIdsRef.current.has(row.id) || row.expired) return;
    const enabled = !row.enabled;
    pendingTokenIdsRef.current = mutationSet(pendingTokenIdsRef.current, row.id, true);
    setPendingTokenIds(new Set(pendingTokenIdsRef.current));
    try {
      const msg = await HttpUtil.post(`/panel/api/setting/myApiTokens/setEnabled/${row.id}`, { enabled }, {
        silentSuccess: true,
      }) as ApiMsg;
      if (msg?.success) {
        setApiTokens((current) => current.map((token) => (
          token.id === row.id ? { ...token, enabled } : token
        )));
      }
    } finally {
      pendingTokenIdsRef.current = mutationSet(pendingTokenIdsRef.current, row.id, false);
      setPendingTokenIds(new Set(pendingTokenIdsRef.current));
    }
  }

  function formatTokenDate(timestamp: number): string {
    if (!timestamp) return '';
    return IntlUtil.formatDate(apiTokenTimestampMilliseconds(timestamp));
  }

  function scopeLabel(scope: string): string {
    if (scope === 'clients:read') return t('pages.settings.security.apiTokenScopeClientsRead');
    if (scope === 'clients:create') return t('pages.settings.security.apiTokenScopeClientsCreate');
    if (scope === 'custom-panel:manage') {
      return t('pages.settings.security.apiTokenScopeCustomPanelManage', { defaultValue: 'Custom panel bot' });
    }
    if (scope === '*') return t('pages.settings.security.apiTokenScopeFullAccess');
    return scope;
  }

  return (
    <div className="api-token-section">
      {messageContextHolder}
      {modalContextHolder}

      <div className="api-token-header">
        <div className="api-token-header-copy">
          <strong>
            <KeyOutlined /> {t('pages.apiKeys.title', { defaultValue: 'My API Keys' })}
          </strong>
          <p className="api-token-hint">
            {t('pages.apiKeys.hint', { defaultValue: 'These keys are scoped to your own account. Use them to connect a Telegram bot or other tools to manage your clients.' })}
          </p>
        </div>
        <Space>
          <Button
            size="small"
            icon={<ReloadOutlined />}
            loading={apiTokensLoading}
            onClick={() => void loadApiTokens()}
          >
            {t('refresh')}
          </Button>
          <Button type="primary" size="small" onClick={openCreateModal}>
            + {t('pages.settings.security.apiTokenNew')}
          </Button>
        </Space>
      </div>

      {apiTokensError && (
        <Alert
          type="error"
          showIcon
          title={apiTokensError}
          action={(
            <Button size="small" onClick={() => void loadApiTokens()}>
              {t('pages.settings.security.apiTokenRetry')}
            </Button>
          )}
        />
      )}

      <Spin spinning={apiTokensLoading}>
        {!apiTokens.length && !apiTokensLoading && !apiTokensError && (
          <Empty description={t('pages.settings.security.apiTokenEmpty')} />
        )}

        <div className="api-token-list">
          {apiTokens.map((row) => (
            <div
              key={row.id}
              className={`api-token-row${row.enabled && !row.expired ? '' : ' disabled'}`}
            >
              <div className="api-token-row-head">
                <div className="api-token-name-wrap">
                  <Space size={6} wrap>
                    <span className="api-token-name">{row.name}</span>
                    <Tag color="blue">{t('pages.settings.security.apiTokenKindDelegated')}</Tag>
                    {row.expired && (
                      <Tag color="error">{t('pages.settings.security.apiTokenExpired')}</Tag>
                    )}
                    {!row.expired && !row.enabled && (
                      <Tag>{t('pages.settings.security.apiTokenDisabled')}</Tag>
                    )}
                  </Space>
                  <span className="api-token-created">
                    {t('pages.settings.security.apiTokenCreatedAt', { date: formatTokenDate(row.createdAt) })}
                  </span>
                </div>
                <div className="api-token-actions">
                  <Switch
                    size="small"
                    checked={row.enabled}
                    disabled={row.expired}
                    loading={pendingTokenIds.has(row.id)}
                    aria-label={t('pages.settings.security.apiTokenEnabledLabel', { name: row.name })}
                    onChange={() => void toggleTokenEnabled(row)}
                  />
                  <Button
                    size="small"
                    danger
                    type="text"
                    disabled={pendingTokenIds.has(row.id)}
                    onClick={() => confirmDeleteToken(row)}
                  >
                    {t('delete')}
                  </Button>
                </div>
              </div>

              <div className="api-token-details">
                <span className="api-token-expiry">
                  {row.expiresAt > 0
                    ? t('pages.settings.security.apiTokenExpiresAt', { date: formatTokenDate(row.expiresAt) })
                    : t('pages.settings.security.apiTokenNeverExpires')}
                </span>
              </div>

              <div className="api-token-scopes">
                {row.scopes.map((scope) => (
                  <Tag key={scope}>{scopeLabel(scope)}</Tag>
                ))}
              </div>
            </div>
          ))}
        </div>
      </Spin>

      <Modal
        open={createOpen}
        title={t('pages.settings.security.apiTokenNew')}
        confirmLoading={creating}
        okText={t('pages.settings.security.apiTokenCreate')}
        cancelText={t('cancel')}
        closable={!creating}
        keyboard={!creating}
        mask={{ closable: !creating }}
        destroyOnHidden
        onOk={() => tokenForm.submit()}
        onCancel={closeCreateModal}
      >
        <Form<CreateFormValues>
          form={tokenForm}
          layout="vertical"
          requiredMark="optional"
          onFinish={(values) => void createApiToken(values)}
        >
          <Form.Item
            name="name"
            label={t('pages.settings.security.apiTokenName')}
            rules={[
              { required: true, whitespace: true, message: t('pages.settings.security.apiTokenNameRequired') },
              { max: 64, message: t('pages.settings.security.apiTokenNameTooLong') },
            ]}
          >
            <Input
              maxLength={64}
              autoComplete="off"
              placeholder={t('pages.settings.security.apiTokenNamePlaceholder')}
            />
          </Form.Item>

          <Form.Item
            name="scopes"
            label={t('pages.apiKeys.scopes', { defaultValue: 'Scopes' })}
            rules={[{ required: true, message: t('pages.settings.security.apiTokenScopeRequired', { defaultValue: 'Select at least one scope.' }) }]}
          >
            <Checkbox.Group options={API_TOKEN_SCOPES.map((scope) => ({
              label: scopeLabel(scope),
              value: scope,
            }))} />
          </Form.Item>

          <Form.Item
            name="expiryDays"
            label={t('pages.settings.security.apiTokenExpiry')}
            extra={t('pages.settings.security.apiTokenExpiryHint')}
            rules={[{ required: true }]}
          >
            <Select options={API_TOKEN_EXPIRY_DAYS.map((days) => ({
              value: days,
              label: days > 0
                ? t('pages.settings.security.apiTokenExpiryDays', { count: days })
                : t('pages.settings.security.apiTokenNeverExpires'),
            }))} />
          </Form.Item>
        </Form>
      </Modal>

      <Modal
        open={!!createdToken}
        title={t('pages.settings.security.apiTokenCreatedTitle')}
        okText={t('done')}
        closable={false}
        keyboard={false}
        mask={{ closable: false }}
        cancelButtonProps={{ style: { display: 'none' } }}
        okButtonProps={{ disabled: !createdTokenAcknowledged }}
        destroyOnHidden
        onOk={() => setCreatedToken(null)}
      >
        <Alert
          type="warning"
          showIcon
          className="api-token-form-alert"
          title={t('pages.settings.security.apiTokenCreatedNotice')}
        />
        <div className="api-token-value-wrap">
          <code className="api-token-value" aria-label={t('pages.settings.security.apiTokenValue')}>
            {createdToken?.token}
          </code>
          <Button
            size="small"
            type="primary"
            onClick={() => createdToken && void copyToken(createdToken.token)}
          >
            {t('copy')}
          </Button>
        </div>
        <Checkbox
          className="api-token-save-acknowledgement"
          checked={createdTokenAcknowledged}
          onChange={(event) => setCreatedTokenAcknowledged(event.target.checked)}
        >
          {t('pages.settings.security.apiTokenSavedAcknowledgement')}
        </Checkbox>
      </Modal>
    </div>
  );
}
