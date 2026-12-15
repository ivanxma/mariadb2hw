# Shared schema check for the MariaDB source and the MySQL/HeatWave target.
# The caller validates the schema name before passing it here.
employee_schema_query() {
    cat <<SQL
SELECT COUNT(*) = 6 AND SUM(
  IS_NULLABLE = 'NO' AND EXTRA = '' AND CASE ORDINAL_POSITION
    WHEN 1 THEN COLUMN_NAME = 'emp_no' AND DATA_TYPE = 'int' AND COLUMN_TYPE NOT LIKE '%unsigned%' AND COLUMN_KEY = 'PRI'
    WHEN 2 THEN COLUMN_NAME = 'birth_date' AND DATA_TYPE = 'date'
    WHEN 3 THEN COLUMN_NAME = 'first_name' AND DATA_TYPE = 'varchar' AND CHARACTER_MAXIMUM_LENGTH = 14 AND CHARACTER_SET_NAME = 'utf8mb4'
    WHEN 4 THEN COLUMN_NAME = 'last_name' AND DATA_TYPE = 'varchar' AND CHARACTER_MAXIMUM_LENGTH = 16 AND CHARACTER_SET_NAME = 'utf8mb4'
    WHEN 5 THEN COLUMN_NAME = 'gender' AND BINARY COLUMN_TYPE = 'enum(''M'',''F'')'
    WHEN 6 THEN COLUMN_NAME = 'hire_date' AND DATA_TYPE = 'date'
    ELSE FALSE END
) = 6 AND SUM(COLUMN_KEY = 'PRI') = 1
AND EXISTS (SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$1' AND TABLE_NAME = 'employees' AND ENGINE = 'InnoDB')
FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '$1' AND TABLE_NAME = 'employees';
SQL
}
