# Smoke test: loads full_schema.sql into a throwaway Postgres (pip install pgserver).
# pgserver lacks pgcrypto/btree_gist, so those two are stubbed/stripped in a TEST COPY only.
import pgserver, subprocess, tempfile, re
s=pgserver.get_server(tempfile.mkdtemp()); uri=s.get_uri()
sql=open('full_schema.sql').read()
sql=re.sub(r"create extension if not exists (pgcrypto with schema extensions|btree_gist);","",sql)
sql=re.sub(r"alter table public\.doctor_work_shifts\s+add constraint doctor_work_shifts_no_overlap.*?where \(is_active\);","",sql,flags=re.S)
stub="create schema if not exists extensions; create function extensions.gen_salt(text) returns text language sql as $$ select 'x' $$; create function extensions.crypt(p text, s text) returns text language sql as $$ select md5(p) $$;"
open('/tmp/test_full.sql','w').write(stub+sql)
for f in ['test/00_supabase_stubs.sql','/tmp/test_full.sql','test/10_smoke.sql']:
    p=subprocess.run(['psql',uri,'-v','ON_ERROR_STOP=1','-q','-f',f],capture_output=True,text=True)
    print(f,'rc',p.returncode); print(p.stdout[-2500:]); print(p.stderr[-1800:])
    if p.returncode: break
